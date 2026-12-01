#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Agent Overwatch — Bus / Secret / Health Watcher
#
# Prints one line per event so a background watcher (any monitor, cron job or shell loop) can
# surface activity while QA and dev subagents are idle between turns.
#
#   BUS: <bus header>                       new "### [YYYY-MM-DD ...]" entry
#   SECRET? <file>:<line> <pattern-name>    possible secret (content NEVER shown)
#   CHECK-FAIL <n>: <last output line>      --check number <n> exited non-zero
#   CHECK-FAIL <n>: [streak=<k>] <line>     same check failing k>1 times in a row
#   LEASE stale: <id> last_seen <ts>        coordinator lease has expired
#   LEASE holder changed: <old> -> <new>    lease moved to a different id
#   PEER: <id> <from> -> <to> | <type> <s>  new peer_comms.jsonl control message
#   UNACKED: <id> to=<to> age=<m>m (<type>) QA_REQ/BRIEF past --qa-req-timeout
#
# Seen bus entries, secret hits, peer messages, and unacked alerts are
# content-hashed in the state file (hashes only, never raw lines or secret
# text), so a truncated or rewritten log is never re-emitted.
#
# Exits 0 on every normal run (2 on usage errors). In --once mode it prints
# nothing when nothing is new.
# -----------------------------------------------------------------------------
set -uo pipefail

BUS_LIST=()
PEER_LIST=()
STATE=".overwatch/watch.state"
ALLOWLIST=".overwatch/secret-allowlist"
LEASE=""
INTERVAL=120
ONCE=false
SINCE_NOW=false
CHECK_TIMEOUT=60
QA_REQ_TIMEOUT=""
QA_REQ_TIMEOUT_SET=false
CHECKS=()
# Cap the number of remembered content hashes so watch.state stays bounded.
SEEN_CAP=2000

show_help() {
  cat <<'EOF'
Agent Overwatch — Bus / Secret / Health Watcher

Usage:
  overwatch_watch.sh [--bus PATH]... [--state FILE] [--interval SEC] [--once]
                     [--check 'CMD']... [--allowlist FILE] [--lease FILE]
                     [--check-timeout SEC] [--since-now]
                     [--peer-comms PATH]... [--qa-req-timeout MIN]

Options:
  --bus PATH          Bus file to follow (repeatable; default: ./AGENT_BUS.md).
                      When multiple --bus paths are given, BUS:/SECRET? lines
                      are prefixed with [<path>].
  --state FILE        Offset state file (default: .overwatch/watch.state).
                      Handles truncation/rewrite of the bus by rescanning.
  --interval SEC      Loop period in seconds (default: 120). Ignored with --once.
  --once              Run a single pass and exit (silent when nothing is new).
  --check 'CMD'       Health check run via 'bash -c' each pass (repeatable).
                      Non-zero exit prints: CHECK-FAIL <n>: <last line, 160 chars>
  --check-timeout SEC Per-check timeout when 'timeout' is available (default 60).
  --allowlist FILE    ERE patterns (one per line, '#' comments) whose matches
                      are not reported (default: .overwatch/secret-allowlist).
                      Each pattern is tested against the matched text and, for
                      key=value hits, against the value alone.
  --lease FILE        Coordinator lease (default: <first bus dir>/status/coordinator.lease).
  --peer-comms PATH   Peer control-plane JSONL (peer_comms.jsonl) to follow
                      (repeatable). New messages print:
                      PEER: <id> <from> -> <to> | <type> <summary>
                      (prefixed with [<path>] when multiple --peer-comms are
                      given; redacted if a field matches a secret pattern).
  --qa-req-timeout MIN Alert once when a QA_REQ or BRIEF in --peer-comms goes
                      unanswered for >= MIN minutes:
                      UNACKED: <id> to=<to> age=<m>m (<type>)
  --since-now         With no state yet, start at the current end of the bus /
                      peer-comms instead of reporting every existing record.
  -h, --help          Show this help.

Output prefixes: "BUS: ", "SECRET? ", "CHECK-FAIL ", "LEASE ", "PEER: ", "UNACKED: ".
The --state file is refused if it resolves to the same path as any --bus or
--peer-comms. Seen bus entries, secret hits, peer messages, and unacked alerts
are content-hashed in the state file (hashes only) so a truncated or rewritten
log is not re-emitted.
Example (background watcher / plain loop):
  overwatch_watch.sh --interval 120 --check 'curl -fsS http://localhost:8080/health'
EOF
}

die_usage() { echo "[ERROR] $1" >&2; echo "Run '$0 --help' for usage." >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) show_help; exit 0 ;;
    --once) ONCE=true; shift ;;
    --since-now) SINCE_NOW=true; shift ;;
    --bus|--state|--interval|--check|--allowlist|--lease|--check-timeout|--peer-comms|--qa-req-timeout)
      [[ $# -ge 2 ]] || die_usage "$1 requires a value"
      case "$1" in
        --bus) BUS_LIST+=("$2") ;;
        --state) STATE="$2" ;;
        --interval) INTERVAL="$2" ;;
        --check) CHECKS+=("$2") ;;
        --allowlist) ALLOWLIST="$2" ;;
        --lease) LEASE="$2" ;;
        --check-timeout) CHECK_TIMEOUT="$2" ;;
        --peer-comms) PEER_LIST+=("$2") ;;
        --qa-req-timeout) QA_REQ_TIMEOUT="$2"; QA_REQ_TIMEOUT_SET=true ;;
      esac
      shift 2 ;;
    *) die_usage "Unknown argument: $1" ;;
  esac
done

if [[ ${#BUS_LIST[@]} -eq 0 ]]; then
  BUS_LIST=("./AGENT_BUS.md")
fi
[[ "$INTERVAL" =~ ^[0-9]+$ && "$INTERVAL" -ge 1 ]] || die_usage "--interval must be a positive integer"
[[ "$CHECK_TIMEOUT" =~ ^[0-9]+$ && "$CHECK_TIMEOUT" -ge 1 ]] || die_usage "--check-timeout must be a positive integer"
if [[ "$QA_REQ_TIMEOUT_SET" == true ]]; then
  [[ "$QA_REQ_TIMEOUT" =~ ^[0-9]+$ && "$((10#$QA_REQ_TIMEOUT))" -ge 1 ]] || die_usage "--qa-req-timeout must be a positive integer"
  QA_REQ_TIMEOUT=$((10#$QA_REQ_TIMEOUT))
fi
if [[ -n "${OVERWATCH_NOW_EPOCH:-}" ]]; then
  [[ "${OVERWATCH_NOW_EPOCH}" =~ ^[0-9]+$ ]] || die_usage "OVERWATCH_NOW_EPOCH must be a non-negative integer"
fi
[[ -n "$LEASE" ]] || LEASE="$(dirname "${BUS_LIST[0]}")/status/coordinator.lease"

# Canonicalize a path for identity comparison (resolves symlinks/.. when the
# file exists; otherwise normalizes the parent dir + basename).
canon_path() { # $1 = path -> canonical path (best effort, portable)
  local p="$1" d b
  if [[ -e "$p" ]]; then
    d="$(cd "$(dirname "$p")" 2>/dev/null && pwd -P)" || { printf '%s' "$p"; return; }
    b="$(basename "$p")"
    printf '%s/%s' "$d" "$b"
  else
    d="$(cd "$(dirname "$p")" 2>/dev/null && pwd -P)" || d="$(dirname "$p")"
    printf '%s/%s' "$d" "$(basename "$p")"
  fi
}

# The state file must never alias any bus or peer-comms file: a watcher that
# wrote its offsets over a log it watches would corrupt the log.
STATE_CANON="$(canon_path "$STATE")"
for _p in "${BUS_LIST[@]}"; do
  if [[ "$STATE_CANON" == "$(canon_path "$_p")" ]]; then
    die_usage "--state must not be the same path as --bus ($STATE)"
  fi
done
for _p in ${PEER_LIST[@]+"${PEER_LIST[@]}"}; do
  if [[ "$STATE_CANON" == "$(canon_path "$_p")" ]]; then
    die_usage "--state must not be the same path as --peer-comms ($STATE)"
  fi
done

# -----------------------------------------------------------------------------
# Secret patterns: "name|flags|ERE". Same family as verify_atomic_branch.sh,
# plus a generic key=value credential assignment. flags: i = case-insensitive,
# v = key=value pattern (allowlist also tested against the value part).
# -----------------------------------------------------------------------------
SECRET_PATTERNS=(
  'Private Key Block||BEGIN[[:space:]]+([A-Za-z0-9_-]+[[:space:]]+)?PRIVATE KEY'
  'Tailscale Auth Key||tskey-auth-[a-zA-Z0-9_-]+'
  'GitHub Classic PAT||ghp_[a-zA-Z0-9]{20,}'
  'GitHub Fine-Grained PAT||github_pat_[a-zA-Z0-9_]{20,}'
  'OpenAI/Anthropic API Key||sk-[a-zA-Z0-9_-]{20,}'
  'AWS Access Key ID||AKIA[0-9A-Z]{16}'
  "Hardcoded Password/Secret Assignment|v|(PASSWORD|PASSWD|SECRET_KEY|API_SECRET)[[:space:]]*[:=][[:space:]]*[\"'][^\"' ]{8,}[\"']"
  'Generic Credential Assignment|iv|(password|token|secret|api_?key)[[:space:]]*[:=][[:space:]]*[^[:space:]]{8,}'
)

# Values that are obviously placeholders, not credentials.
PLACEHOLDER_RE='^["'\''`]?(<|\{\{|\$\{|\$[A-Za-z_]|\*\*\*|xxx)|REDACTED|CHANGEME|placeholder|example|your_|dummy'

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ao-watch.XXXXXX")" || exit 0
trap 'rm -rf "$WORK_DIR"' EXIT
ALLOW_CLEAN="$WORK_DIR/allow"

# Keep valid patterns only; an invalid ERE is dropped with a warning instead of
# silently breaking every other allowlist entry.
load_allowlist() {
  : > "$ALLOW_CLEAN"
  [[ -f "$ALLOWLIST" ]] || return 0
  local pat n=0 rc
  while IFS= read -r pat || [[ -n "$pat" ]]; do
    n=$((n + 1))
    pat="${pat%$'\r'}"
    [[ "$pat" =~ ^[[:space:]]*(#|$) ]] && continue
    # Non-empty input: busybox grep only compiles the regex once it reads a line.
    printf 'x\n' | grep -qE -- "$pat" 2>/dev/null; rc=$?
    if (( rc == 2 )); then
      echo "[WARN] ignoring invalid allowlist regex at ${ALLOWLIST}:${n}" >&2
      continue
    fi
    printf '%s\n' "$pat" >> "$ALLOW_CLEAN"
  done < "$ALLOWLIST"
}

allowlisted() { # $1 = text
  [[ -s "$ALLOW_CLEAN" ]] || return 1
  printf '%s\n' "$1" | grep -qE -f "$ALLOW_CLEAN" 2>/dev/null
}

# Scan a file; print "SECRET? <label>:<line+base> <name>" per non-allowlisted,
# not-yet-seen hit. Records hit line numbers in $WORK_DIR/hitlines for header
# redaction and dedups on hash(pattern + line text) via the S_SEEN_SEC set, so a
# truncated/rewritten log never re-alerts on a secret already reported. Only the
# hash is remembered — never the matched line or secret text.
scan_secrets() { # $1=file $2=label $3=line-number base [$4=prefix] [$5=hash_prefix]
  local file="$1" label="$2" base="$3" prefix="${4:-}" hpref="${5:-}"
  local entry name flags re gflags hits l lnum match value sh
  for entry in "${SECRET_PATTERNS[@]}"; do
    name="${entry%%|*}"; entry="${entry#*|}"
    flags="${entry%%|*}"; re="${entry#*|}"
    gflags="-noE"; [[ "$flags" == *i* ]] && gflags="-noiE"
    hits="$(grep "$gflags" -- "$re" "$file" 2>/dev/null || true)"
    [[ -n "$hits" ]] || continue
    while IFS= read -r l; do
      lnum="${l%%:*}"; match="${l#*:}"
      if [[ "$flags" == *v* ]]; then
        value="$(printf '%s' "$match" | sed -E 's/^[^:=]*[:=][[:space:]]*//')"
        if printf '%s\n' "$value" | grep -qiE "$PLACEHOLDER_RE"; then continue; fi
        if allowlisted "$value"; then continue; fi
      fi
      if allowlisted "$match"; then continue; fi
      if [[ -n "$hpref" ]]; then
        sh="$(printf '%s\n%s\n%s' "$hpref" "$name" "$match" | content_hash)"
      else
        sh="$(printf '%s\n%s' "$name" "$match" | content_hash)"
      fi
      if seen_has "$S_SEEN_SEC" "$sh"; then
        # Already reported; still record the line for header redaction.
        echo "$lnum" >> "$WORK_DIR/hitlines"
        continue
      fi
      seen_add S_SEEN_SEC "$sh"
      echo "SECRET? ${prefix}${label}:$((lnum + base)) ${name}"
      echo "$lnum" >> "$WORK_DIR/hitlines"
    done <<< "$hits"
  done
}

# Contains a secret? (used to redact check output before printing)
has_secret() {
  local entry flags re gflags
  for entry in "${SECRET_PATTERNS[@]}"; do
    entry="${entry#*|}"; flags="${entry%%|*}"; re="${entry#*|}"
    gflags="-qE"; [[ "$flags" == *i* ]] && gflags="-qiE"
    if printf '%s\n' "$1" | grep "$gflags" -- "$re" 2>/dev/null; then return 0; fi
  done
  return 1
}

# content_hash: a short stable hash of its stdin (cksum is universal; its
# "<crc> <bytes>" output distinguishes same-CRC/different-length inputs).
content_hash() { cksum | tr -d ' '; }
path_key() { canon_path "$1" | content_hash; }

# ---------------------------- state (key=value) ------------------------------
# Plain variables (no associative arrays) so this runs on bash 3.2 as well.
# Seen-hash sets are stored as a single space-separated token list per key; only
# hashes/counters live in the state file — never raw log lines or secret text.
S_OFFSET=""; S_OFFSET_HASH=""; S_LEASE_ID=""; S_LEASE_WARNED=""
S_SEEN_BUS=""; S_SEEN_SEC=""; S_SEEN_PEER=""; S_SEEN_UNACKED=""
S_STREAKS=""; S_PEER_OFFSET=""; S_PEER_OFFSET_HASH=""
S_BUS_KEYS=""; S_PEER_KEYS=""

key_list_add() { # $1 = var name, $2 = key
  local cur="${!1}"
  case " $cur " in *" $2 "*) return 0 ;; esac
  cur="${cur} $2"
  cur="${cur# }"
  printf -v "$1" '%s' "$cur"
}

bus_state_get() { # $1 = key, $2 = index -> prints "off|hash"
  local k="$1" idx="$2" vo="AO_BUS_OFF_${1}" vh="AO_BUS_HASH_${1}"
  if [[ -n "${!vo:-}" ]]; then
    printf '%s|%s' "${!vo}" "${!vh:-}"
  elif (( idx == 0 )) && [[ -n "$S_OFFSET" ]]; then
    printf '%s|%s' "$S_OFFSET" "$S_OFFSET_HASH"
  else
    printf '|'
  fi
}

bus_state_set() { # $1 = key, $2 = index, $3 = off, $4 = hash
  local k="$1" idx="$2" off="$3" h="$4"
  key_list_add S_BUS_KEYS "$k"
  printf -v "AO_BUS_OFF_${k}" '%s' "$off"
  printf -v "AO_BUS_HASH_${k}" '%s' "$h"
  if (( idx == 0 )); then
    S_OFFSET="$off"
    S_OFFSET_HASH="$h"
  fi
}

peer_state_get() { # $1 = key, $2 = index -> prints "off|hash"
  local k="$1" idx="$2" vo="AO_PEER_OFF_${1}" vh="AO_PEER_HASH_${1}"
  if [[ -n "${!vo:-}" ]]; then
    printf '%s|%s' "${!vo}" "${!vh:-}"
  elif (( idx == 0 )) && [[ -n "$S_PEER_OFFSET" ]]; then
    printf '%s|%s' "$S_PEER_OFFSET" "$S_PEER_OFFSET_HASH"
  else
    printf '|'
  fi
}

peer_state_set() { # $1 = key, $2 = index, $3 = off, $4 = hash
  local k="$1" idx="$2" off="$3" h="$4"
  key_list_add S_PEER_KEYS "$k"
  printf -v "AO_PEER_OFF_${k}" '%s' "$off"
  printf -v "AO_PEER_HASH_${k}" '%s' "$h"
  if (( idx == 0 )); then
    S_PEER_OFFSET="$off"
    S_PEER_OFFSET_HASH="$h"
  fi
}

read_state() {
  local k v
  for k in $S_BUS_KEYS; do
    unset "AO_BUS_OFF_${k}" "AO_BUS_HASH_${k}" 2>/dev/null || true
  done
  for k in $S_PEER_KEYS; do
    unset "AO_PEER_OFF_${k}" "AO_PEER_HASH_${k}" 2>/dev/null || true
  done
  S_OFFSET=""; S_OFFSET_HASH=""; S_LEASE_ID=""; S_LEASE_WARNED=""
  S_SEEN_BUS=""; S_SEEN_SEC=""; S_SEEN_PEER=""; S_SEEN_UNACKED=""
  S_STREAKS=""; S_PEER_OFFSET=""; S_PEER_OFFSET_HASH=""
  S_BUS_KEYS=""; S_PEER_KEYS=""
  [[ -f "$STATE" ]] || return 0
  while IFS='=' read -r k v; do
    v="${v%$'\r'}"
    case "$k" in
      offset) S_OFFSET="$v" ;;
      offset_hash) S_OFFSET_HASH="$v" ;;
      lease_id) S_LEASE_ID="$v" ;;
      lease_warned) S_LEASE_WARNED="$v" ;;
      seen_bus) S_SEEN_BUS="$v" ;;
      seen_sec) S_SEEN_SEC="$v" ;;
      seen_peer) S_SEEN_PEER="$v" ;;
      seen_unacked) S_SEEN_UNACKED="$v" ;;
      streaks) S_STREAKS="$v" ;;
      peer_offset) S_PEER_OFFSET="$v" ;;
      peer_offset_hash) S_PEER_OFFSET_HASH="$v" ;;
      bus_*)
        k="${k#bus_}"
        if [[ "$k" =~ ^[0-9]+$ ]]; then
          key_list_add S_BUS_KEYS "$k"
          printf -v "AO_BUS_OFF_${k}" '%s' "${v%%|*}"
          printf -v "AO_BUS_HASH_${k}" '%s' "${v#*|}"
        fi
        ;;
      peer_*)
        k="${k#peer_}"
        if [[ "$k" =~ ^[0-9]+$ ]]; then
          key_list_add S_PEER_KEYS "$k"
          printf -v "AO_PEER_OFF_${k}" '%s' "${v%%|*}"
          printf -v "AO_PEER_HASH_${k}" '%s' "${v#*|}"
        fi
        ;;
    esac
  done < "$STATE"
}
write_state() {
  local dir tmp k vo vh
  dir="$(dirname "$STATE")"
  mkdir -p "$dir" 2>/dev/null || { echo "[WARN] cannot create $dir" >&2; return 0; }
  tmp="$(mktemp "$dir/.watch.state.XXXXXX")" || return 0
  {
    printf 'offset=%s\noffset_hash=%s\nlease_id=%s\nlease_warned=%s\n' \
      "$S_OFFSET" "$S_OFFSET_HASH" "$S_LEASE_ID" "$S_LEASE_WARNED"
    printf 'seen_bus=%s\nseen_sec=%s\nseen_peer=%s\nseen_unacked=%s\nstreaks=%s\n' \
      "$S_SEEN_BUS" "$S_SEEN_SEC" "$S_SEEN_PEER" "$S_SEEN_UNACKED" "$S_STREAKS"
    printf 'peer_offset=%s\npeer_offset_hash=%s\n' \
      "$S_PEER_OFFSET" "$S_PEER_OFFSET_HASH"
    for k in $S_BUS_KEYS; do
      vo="AO_BUS_OFF_${k}"; vh="AO_BUS_HASH_${k}"
      printf 'bus_%s=%s|%s\n' "$k" "${!vo:-}" "${!vh:-}"
    done
    for k in $S_PEER_KEYS; do
      vo="AO_PEER_OFF_${k}"; vh="AO_PEER_HASH_${k}"
      printf 'peer_%s=%s|%s\n' "$k" "${!vo:-}" "${!vh:-}"
    done
  } > "$tmp"
  mv -f "$tmp" "$STATE"
}

prefix_hash() { # $1=file $2=line count -> hash of the first N lines
  head -n "$2" "$1" | cksum | cut -d' ' -f1
}

# seen_has SET HASH -> 0 if HASH is already in the space-separated SET
seen_has() { case " $1 " in *" $2 "*) return 0 ;; *) return 1 ;; esac; }
# seen_add VARNAME HASH -> append HASH to the named set, trimming to SEEN_CAP.
seen_add() { # $1 = state var name, $2 = hash
  local cur="${!1}"
  cur="${cur} $2"
  # Trim oldest tokens if over the cap (keep the last SEEN_CAP).
  local n
  n="$(printf '%s' "$cur" | wc -w | tr -d ' ')"
  if [[ "$n" =~ ^[0-9]+$ ]] && (( n > SEEN_CAP )); then
    cur="$(printf '%s\n' "$cur" | tr ' ' '\n' | grep -v '^$' | tail -n "$SEEN_CAP" | tr '\n' ' ')"
    cur="${cur% }"
  fi
  cur="${cur# }"
  cur="${cur% }"
  printf -v "$1" '%s' "$cur"
}

# ------------------------------- bus pass ------------------------------------
check_bus_one() { # $1 = bus_file, $2 = index, $3 = prefix
  local bus_file="$1" idx="$2" prefix="$3"
  if [[ ! -f "$bus_file" ]]; then
    echo "[WARN] bus not found: $bus_file" >&2
    return 0
  fi
  local key st stored_off stored_hash total offset start new hdr lnum text bcanon hpref=""
  key="$(path_key "$bus_file")"
  st="$(bus_state_get "$key" "$idx")"
  stored_off="${st%%|*}"
  stored_hash="${st#*|}"
  bcanon="$(canon_path "$bus_file")"
  (( idx > 0 )) && hpref="$bcanon"

  total="$(wc -l < "$bus_file" | tr -d ' ')"
  # Count a final line without trailing newline too.
  if [[ -s "$bus_file" && -n "$(tail -c 1 "$bus_file")" ]]; then total=$((total + 1)); fi

  if [[ -z "$stored_off" ]]; then
    if [[ "$SINCE_NOW" == true ]]; then
      bus_state_set "$key" "$idx" "$total" "$( (( total > 0 )) && prefix_hash "$bus_file" "$total" )"
      return 0
    fi
    offset=0
  else
    offset="$stored_off"
    [[ "$offset" =~ ^[0-9]+$ ]] || offset=0
    if (( offset > total )); then
      echo "BUS: ${prefix}(bus shrank from $offset to $total lines; rescanning from the top)"
      offset=0
    elif (( offset > 0 )) && [[ "$(prefix_hash "$bus_file" "$offset")" != "$stored_hash" ]]; then
      echo "BUS: ${prefix}(bus rewritten within its first $offset lines; rescanning from the top)"
      offset=0
    fi
  fi

  if (( total > offset )); then
    start=$((offset + 1))
    new="$WORK_DIR/new"
    tail -n "+$start" "$bus_file" > "$new"
    : > "$WORK_DIR/hitlines"
    scan_secrets "$new" "$bus_file" "$offset" "$prefix" "$hpref"
    hdr="$(grep -nE '^### \[[0-9]{4}-' "$new" || true)"
    if [[ -n "$hdr" ]]; then
      local hh
      while IFS= read -r l; do
        lnum="${l%%:*}"; text="${l#*:}"; text="${text#\#\#\# }"
        # Dedup on the raw header text so a rewrite/truncation that forces a
        # rescan never re-emits a header already reported. Only the hash is kept.
        if [[ -n "$hpref" ]]; then
          hh="$(printf '%s\n%s' "$hpref" "$text" | content_hash)"
        else
          hh="$(printf '%s' "$text" | content_hash)"
        fi
        if seen_has "$S_SEEN_BUS" "$hh"; then
          continue
        fi
        seen_add S_SEEN_BUS "$hh"
        if grep -qx "$lnum" "$WORK_DIR/hitlines"; then
          echo "BUS: ${prefix}<header at line $((lnum + offset)) redacted: possible secret>"
        else
          echo "BUS: ${prefix}${text:0:240}"
        fi
      done <<< "$hdr"
    fi
  fi
  bus_state_set "$key" "$idx" "$total" "$( (( total > 0 )) && prefix_hash "$bus_file" "$total" )"
}

check_bus() {
  local idx=0 multi=false prefix="" bf
  (( ${#BUS_LIST[@]} > 1 )) && multi=true
  for bf in "${BUS_LIST[@]}"; do
    [[ "$multi" == true ]] && prefix="[${bf}] "
    check_bus_one "$bf" "$idx" "$prefix"
    idx=$((idx + 1))
  done
}

# streak_get IDX -> current failure streak count for check IDX (0 if none)
streak_get() { # $1 = index
  local tok
  for tok in $S_STREAKS; do
    case "$tok" in "$1":*) printf '%s' "${tok#*:}"; return 0 ;; esac
  done
  printf '0'
}
# streak_set IDX COUNT -> store the streak count for check IDX in S_STREAKS
streak_set() { # $1 = index, $2 = count
  local out="" tok found=false
  for tok in $S_STREAKS; do
    case "$tok" in
      "$1":*) out="${out} $1:$2"; found=true ;;
      *) out="${out} ${tok}" ;;
    esac
  done
  [[ "$found" == true ]] || out="${out} $1:$2"
  S_STREAKS="${out# }"
}

# Run a check command with a process-tree timeout. The command is launched under
# bash monitor mode (set -m) so the backgrounded job becomes its own process
# group leader (PGID == PID); on timeout the WHOLE group is signalled (SIGTERM,
# then SIGKILL after a short grace) so an orphaned child `sleep` cannot linger.
# Prints the combined output to stdout and the exit status (124 = timed out) to
# the file $WORK_DIR/check.rc, so callers can read the status after a command
# substitution (which runs in a subshell and cannot export a variable back).
# kill_tree PID PGID: terminate the check and its descendants. A whole-group
# kill (kill -<pgid>) only happens when the job is a genuine group LEADER whose
# group differs from ours — so we can never signal the watcher's own group. If
# that guard fails, fall back to killing the pid plus its direct children.
kill_tree() { # $1 = pid, $2 = pgid, $3 = signal
  local pid="$1" pgid="$2" sig="$3" own
  own="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ')"
  if [[ "$pgid" =~ ^[0-9]+$ && "$pgid" == "$pid" && "$pgid" != "$own" ]]; then
    kill "-${sig}" "-${pgid}" 2>/dev/null && return 0
  fi
  if command -v pkill >/dev/null 2>&1; then pkill "-${sig}" -P "$pid" 2>/dev/null || true; fi
  kill "-${sig}" "$pid" 2>/dev/null || true
}

run_one_check() { # $1 = command
  local cmd="$1" tmpf rcf pid pgid waited=0 rc
  tmpf="$WORK_DIR/check.out"
  rcf="$WORK_DIR/check.rc"
  : > "$tmpf"
  # Monitor mode only around the launch so the job becomes its own group leader.
  set -m 2>/dev/null
  bash -c "$cmd" >"$tmpf" 2>&1 </dev/null &
  pid=$!
  set +m 2>/dev/null
  pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
  [[ "$pgid" =~ ^[0-9]+$ ]] || pgid="$pid"
  while kill -0 "$pid" 2>/dev/null; do
    if (( waited >= CHECK_TIMEOUT * 10 )); then
      kill_tree "$pid" "$pgid" TERM
      sleep 0.5
      kill_tree "$pid" "$pgid" KILL
      wait "$pid" 2>/dev/null
      printf '124' > "$rcf"
      cat "$tmpf"
      return 0
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  wait "$pid"; rc=$?
  printf '%s' "$rc" > "$rcf"
  cat "$tmpf"
  return 0
}

# ------------------------------ checks ---------------------------------------
run_checks() {
  local i=0 cmd out rc last streak
  for cmd in ${CHECKS[@]+"${CHECKS[@]}"}; do
    i=$((i + 1))
    out="$(run_one_check "$cmd")"
    rc="$(cat "$WORK_DIR/check.rc" 2>/dev/null || echo 0)"
    [[ "$rc" =~ ^[0-9]+$ ]] || rc=0
    if (( rc != 0 )); then
      streak="$(streak_get "$i")"
      [[ "$streak" =~ ^[0-9]+$ ]] || streak=0
      streak=$((streak + 1))
      streak_set "$i" "$streak"
      last="$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | tr -d '\r')"
      [[ -n "$last" ]] || last="(exit $rc, no output)"
      (( rc == 124 )) && last="(timed out after ${CHECK_TIMEOUT}s) $last"
      if has_secret "$last"; then last="(exit $rc; output redacted: possible secret)"; fi
      # Keep the "CHECK-FAIL <n>: " prefix byte-for-byte (existing parsers rely
      # on it). The streak marker is added only once a streak exceeds 1.
      if (( streak > 1 )); then
        echo "CHECK-FAIL ${i}: [streak=${streak}] ${last:0:160}"
      else
        echo "CHECK-FAIL ${i}: ${last:0:160}"
      fi
    else
      streak_set "$i" 0
    fi
  done
}

# ------------------------------ lease ----------------------------------------
# "YYYY-MM-DD HH:MM:SS UTC" or ISO "YYYY-MM-DDTHH:MM:SSZ" -> epoch (GNU/busybox/BSD date)
ts_to_epoch() {
  local t="${1% UTC}"; t="${t%Z}"; t="${t/T/ }"
  local re='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}(:[0-9]{2})?$'
  [[ "$t" =~ $re ]] || return 1
  [[ ${#t} -eq 16 ]] && t="$t:00"
  date -u -d "$t" +%s 2>/dev/null || date -u -j -f '%Y-%m-%d %H:%M:%S' "$t" +%s 2>/dev/null
}

check_lease() {
  [[ -f "$LEASE" ]] || return 0
  local k v id="" last_seen="" epoch="" ttl="" now key
  while IFS='=' read -r k v; do
    v="${v%$'\r'}"
    case "$k" in
      id) id="$v" ;; last_seen) last_seen="$v" ;;
      last_seen_epoch) epoch="$v" ;; ttl_min) ttl="$v" ;;
    esac
  done < "$LEASE"
  [[ -n "$id" ]] || return 0
  # Never echo lease fields that look like credentials (a hand-edited file).
  if has_secret "$id"; then id="<redacted id: possible secret>"; fi
  if has_secret "$last_seen"; then last_seen="<redacted>"; fi
  if [[ -n "$S_LEASE_ID" && "$S_LEASE_ID" != "$id" ]]; then
    echo "LEASE holder changed: $S_LEASE_ID -> ${id}"
  fi
  S_LEASE_ID="$id"
  # BRIEF-minimal leases (id/since/last_seen only): derive epoch, default ttl 30.
  [[ "$epoch" =~ ^[0-9]+$ ]] || epoch="$(ts_to_epoch "$last_seen" || true)"
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=30
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 0
  now="$(date -u +%s)"
  if (( now >= epoch + ttl * 60 )); then
    key="${id}|${epoch}"
    if [[ "$S_LEASE_WARNED" != "$key" ]]; then
      echo "LEASE stale: ${id} last_seen ${last_seen}"
      S_LEASE_WARNED="$key"
    fi
  fi
}

# ---------------------------- peer-comms pass --------------------------------
# POSIX awk top-level JSON object parser (fallback when python3 is absent).
# Respects \" and \\ escapes and top-level nesting so forged key/value strings
# inside summary (e.g. "type":"HOLD") never match.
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
function parse_str_array(s, p,   len, c, elem, count, csv) {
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
      if (k == "to") {
        to_count = 1
        to_elems[1] = v
      }
    } else if (c == "[" && k == "to") {
      fields[k] = parse_str_array(s, p)
      p = g_pos
    } else {
      skip_val(s, p)
      p = g_pos
    }
  }
  return 0
}
function clean_line(v) {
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
  rn = 0
}
{
  if ($0 == "" || substr($0, 1, 1) != "{") next
  if (!parse_obj($0)) next
  if (mode == "field") {
    k = ENVIRON["AO_KEY"]
    if (k in fields) printf "%s\n", fields[k]
    exit
  }
  if (mode == "unacked") {
    rn++
    rec_ts[rn] = clean_line(fields["ts"])
    rec_id[rn] = clean_line(fields["id"])
    rec_from[rn] = clean_line(fields["from"])
    rec_to[rn] = clean_line(fields["to"])
    rec_to_n[rn] = to_count
    for (ti = 1; ti <= to_count; ti++) {
      rec_to_el[rn, ti] = clean_line(to_elems[ti])
    }
    rec_type[rn] = clean_line(fields["type"])
    rec_ref[rn] = clean_line(fields["ref"])
    rec_sum[rn] = clean_line(fields["summary"])
    next
  }
  printf "%s\n%s\n%s\n%s\n%s\n",
    clean_line(fields["id"]),
    clean_line(fields["from"]),
    clean_line(fields["to"]),
    clean_line(fields["type"]),
    clean_line(fields["summary"])
  exit
}
END {
  if (mode == "unacked") {
    now_ep = ENVIRON["AO_NOW_EPOCH"] + 0
    tout = ENVIRON["AO_TIMEOUT"] + 0
    for (i = 1; i <= rn; i++) {
      rt = rec_type[i]
      if (rt != "QA_REQ" && rt != "BRIEF") continue
      rid = rec_id[i]
      if (rid == "") continue
      ep = iso_to_epoch(rec_ts[i])
      if (ep < 0) continue
      diff = now_ep - ep
      age_min = (diff <= 0) ? 0 : int(diff / 60)
      if (age_min < tout) continue
      answered = 0
      rfrom = rec_from[i]
      gsub(/^[ \t]+|[ \t]+$/, "", rfrom)
      rref = rec_ref[i]
      gsub(/^[ \t]+|[ \t]+$/, "", rref)
      for (j = i + 1; j <= rn; j++) {
        at = rec_type[j]
        if (at != "ACK" && at != "STATUS" && at != "QA_VERDICT" && at != "RESULT") continue
        af = rec_from[j]
        gsub(/^[ \t]+|[ \t]+$/, "", af)
        in_to = 0
        for (ti = 1; ti <= rec_to_n[i]; ti++) {
          tel = rec_to_el[i, ti]
          gsub(/^[ \t]+|[ \t]+$/, "", tel)
          if (tel != "" && af == tel) { in_to = 1; break }
        }
        if (af != "" && af == rfrom && !in_to) continue
        if (in_to) { answered = 1; break }
        if (rid != "" && index(rec_sum[j], rid) > 0) { answered = 1; break }
        aref = rec_ref[j]
        gsub(/^[ \t]+|[ \t]+$/, "", aref)
        if (rt == "QA_REQ" && index(tolower(af), "qa") > 0 && rref != "" && aref == rref) { answered = 1; break }
      }
      if (!answered) {
        printf "%s\n%s\n%d\n%s\n", rid, rec_to[i], age_min, rt
      }
    }
  }
}
AWK_EOF

# Extract a top-level JSON value for KEY from a single compact line.
peer_field() { # $1 = line, $2 = key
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

# Extract id, from, to, type, summary (one per line, newlines sanitized).
peer_extract() { # $1 = line
  if command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "$1" | python3 -c '
import json, sys
def s(v):
    if isinstance(v, list):
        v = ",".join(str(x) for x in v)
    elif v is None:
        v = ""
    else:
        v = str(v)
    return v.replace("\r", " ").replace("\n", " ")
try:
    obj = json.loads(sys.stdin.read())
except Exception:
    obj = {}
if not isinstance(obj, dict):
    obj = {}
for k in ("id", "from", "to", "type", "summary"):
    sys.stdout.write(s(obj.get(k, "")) + "\n")
' 2>/dev/null || printf '\n\n\n\n\n'
  else
    printf '%s\n' "$1" | AO_MODE=extract awk "$PEER_JSON_AWK" 2>/dev/null || printf '\n\n\n\n\n'
  fi
}

check_peer_one() { # $1 = peer_file, $2 = index, $3 = prefix
  local peer_file="$1" idx="$2" prefix="$3"
  [[ -f "$peer_file" ]] || return 0
  local key st stored_off stored_hash total offset start new line hh id from to type summary raw
  key="$(path_key "$peer_file")"
  st="$(peer_state_get "$key" "$idx")"
  stored_off="${st%%|*}"
  stored_hash="${st#*|}"

  total="$(wc -l < "$peer_file" | tr -d ' ')"
  if [[ -s "$peer_file" && -n "$(tail -c 1 "$peer_file")" ]]; then total=$((total + 1)); fi

  if [[ -z "$stored_off" ]]; then
    if [[ "$SINCE_NOW" == true ]]; then
      peer_state_set "$key" "$idx" "$total" "$( (( total > 0 )) && prefix_hash "$peer_file" "$total" )"
      return 0
    fi
    offset=0
  else
    offset="$stored_off"
    [[ "$offset" =~ ^[0-9]+$ ]] || offset=0
    if (( offset > total )); then
      offset=0
    elif (( offset > 0 )) && [[ "$(prefix_hash "$peer_file" "$offset")" != "$stored_hash" ]]; then
      offset=0
    fi
  fi

  if (( total > offset )); then
    start=$((offset + 1))
    new="$WORK_DIR/peernew"
    tail -n "+$start" "$peer_file" > "$new"
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ -n "$line" ]] || continue
      [[ "$line" == \{* ]] || continue
      # Dedup on the full line hash across truncations/rewrites.
      hh="$(printf '%s' "$line" | content_hash)"
      if seen_has "$S_SEEN_PEER" "$hh"; then continue; fi
      seen_add S_SEEN_PEER "$hh"
      id=""; from=""; to=""; type=""; summary=""
      {
        IFS= read -r id || true
        IFS= read -r from || true
        IFS= read -r to || true
        IFS= read -r type || true
        IFS= read -r summary || true
      } < <(peer_extract "$line")
      # Redact the whole line if any field (or raw escaped JSON) looks like a secret.
      raw="${id} ${from} ${to} ${type} ${summary}"
      if has_secret "$id"; then
        printf 'PEER: %s<redacted id: possible secret>\n' "$prefix"
      elif has_secret "$raw" || has_secret "$line"; then
        printf 'PEER: %s%s <redacted: possible secret>\n' "$prefix" "${id:-<unknown>}"
      else
        printf 'PEER: %s%s %s -> %s | %s %s\n' "$prefix" "$id" "$from" "$to" "$type" "$summary"
      fi
    done < "$new"
  fi
  peer_state_set "$key" "$idx" "$total" "$( (( total > 0 )) && prefix_hash "$peer_file" "$total" )"
}

check_peer_comms() {
  local idx=0 multi=false prefix="" pf
  (( ${#PEER_LIST[@]} > 1 )) && multi=true
  for pf in ${PEER_LIST[@]+"${PEER_LIST[@]}"}; do
    [[ "$multi" == true ]] && prefix="[${pf}] "
    check_peer_one "$pf" "$idx" "$prefix"
    idx=$((idx + 1))
  done
}

unacked_scan() { # $1 = peer_file, $2 = now_epoch, $3 = timeout_min
  local peer_file="$1" now_ep="$2" tout="$3" rc=0
  if command -v python3 >/dev/null 2>&1; then
    AO_NOW_EPOCH="$now_ep" AO_TIMEOUT="$tout" python3 -c '
import json, os, re, sys
from datetime import datetime, timezone

now_epoch = int(os.environ["AO_NOW_EPOCH"])
timeout_min = int(os.environ["AO_TIMEOUT"])
TS_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:Z| UTC)?$")
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
ANS_TYPES = {"ACK", "STATUS", "QA_VERDICT", "RESULT"}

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

recs = []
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
        to_val = obj.get("to", [])
        if isinstance(to_val, list):
            to_list = [clean(x).strip() for x in to_val if clean(x).strip()]
            to_csv = ",".join(clean(x) for x in to_val)
        elif to_val is None:
            to_list = []
            to_csv = ""
        else:
            sval = clean(to_val).strip()
            to_list = [sval] if sval else []
            to_csv = clean(to_val)
        recs.append({
            "ts": clean(obj.get("ts", "")),
            "id": clean(obj.get("id", "")),
            "from": clean(obj.get("from", "")),
            "to_list": to_list,
            "to_csv": to_csv,
            "type": clean(obj.get("type", "")),
            "ref": clean(obj.get("ref", "")),
            "summary": clean(obj.get("summary", "")),
        })

for i, r in enumerate(recs):
    if r["type"] not in ("QA_REQ", "BRIEF"):
        continue
    if not r["id"]:
        continue
    ep = parse_ts(r["ts"])
    if ep is None:
        continue
    age_min = (now_epoch - ep) // 60
    if age_min < 0:
        age_min = 0
    if age_min < timeout_min:
        continue
    answered = False
    rfrom = r["from"].strip()
    to_set = set(r["to_list"])
    rref = r["ref"].strip()
    for j in range(i + 1, len(recs)):
        a = recs[j]
        if a["type"] not in ANS_TYPES:
            continue
        afrom = a["from"].strip()
        if afrom and afrom == rfrom and afrom not in to_set:
            continue
        if afrom in to_set:
            answered = True
            break
        if r["id"] and r["id"] in a["summary"]:
            answered = True
            break
        aref = a["ref"].strip()
        if r["type"] == "QA_REQ" and "qa" in afrom.lower() and rref and aref == rref:
            answered = True
            break
    if not answered:
        sys.stdout.write("%s\n%s\n%d\n%s\n" % (r["id"], r["to_csv"], age_min, r["type"]))
' "$peer_file" || rc=$?
  else
    LC_ALL=C AO_MODE=unacked AO_NOW_EPOCH="$now_ep" AO_TIMEOUT="$tout" \
      awk "$PEER_JSON_AWK" "$peer_file" || rc=$?
  fi
  if (( rc != 0 )); then
    echo "[WARN] unacked_scan parser failed for ${peer_file} (rc=${rc})" >&2
    return 0
  fi
}

check_unacked_requests() {
  [[ -n "$QA_REQ_TIMEOUT" ]] || return 0
  [[ ${#PEER_LIST[@]} -gt 0 ]] || return 0
  local now_epoch
  if [[ -n "${OVERWATCH_NOW_EPOCH:-}" ]]; then
    now_epoch=$((10#${OVERWATCH_NOW_EPOCH}))
  else
    now_epoch="$(date -u +%s)"
  fi
  local multi=false prefix="" pf pcanon req_id req_to req_age req_type uh safe_id safe_to scan_out
  (( ${#PEER_LIST[@]} > 1 )) && multi=true
  for pf in "${PEER_LIST[@]}"; do
    [[ -f "$pf" && -s "$pf" ]] || continue
    [[ "$multi" == true ]] && prefix="[${pf}] "
    pcanon="$(canon_path "$pf")"
    scan_out="$(unacked_scan "$pf" "$now_epoch" "$QA_REQ_TIMEOUT")"
    [[ -n "$scan_out" ]] || continue
    while IFS= read -r req_id && IFS= read -r req_to && IFS= read -r req_age && IFS= read -r req_type; do
      uh="$(printf '%s|%s' "$pcanon" "$req_id" | content_hash)"
      if seen_has "$S_SEEN_UNACKED" "$uh"; then continue; fi
      seen_add S_SEEN_UNACKED "$uh"
      safe_id="$req_id"
      safe_to="$req_to"
      if has_secret "$safe_id"; then safe_id="<redacted id: possible secret>"; fi
      if has_secret "$safe_to"; then safe_to="<redacted: possible secret>"; fi
      if has_secret "${safe_id} ${safe_to}"; then
        printf 'UNACKED: %s<redacted: possible secret> age=%sm (%s)\n' "$prefix" "$req_age" "$req_type"
      else
        printf 'UNACKED: %s%s to=%s age=%sm (%s)\n' "$prefix" "$safe_id" "$safe_to" "$req_age" "$req_type"
      fi
    done <<< "$scan_out"
  done
}

run_pass() {
  read_state
  load_allowlist
  check_bus
  check_peer_comms
  check_unacked_requests
  run_checks
  check_lease
  write_state
}

if [[ "$ONCE" == true ]]; then
  run_pass
  exit 0
fi

while true; do
  run_pass
  sleep "$INTERVAL"
done
