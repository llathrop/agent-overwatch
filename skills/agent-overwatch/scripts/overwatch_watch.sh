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
#
# Seen bus entries, secret hits and peer messages are content-hashed in the
# state file (hashes only, never raw lines or secret text), so a truncated or
# rewritten log is never re-emitted.
#
# Exits 0 on every normal run (2 on usage errors). In --once mode it prints
# nothing when nothing is new.
# -----------------------------------------------------------------------------
set -uo pipefail

BUS="./AGENT_BUS.md"
STATE=".overwatch/watch.state"
ALLOWLIST=".overwatch/secret-allowlist"
LEASE=""
PEER_COMMS=""
INTERVAL=120
ONCE=false
SINCE_NOW=false
CHECK_TIMEOUT=60
CHECKS=()
# Cap the number of remembered content hashes so watch.state stays bounded.
SEEN_CAP=2000

show_help() {
  cat <<'EOF'
Agent Overwatch — Bus / Secret / Health Watcher

Usage:
  overwatch_watch.sh [--bus PATH] [--state FILE] [--interval SEC] [--once]
                     [--check 'CMD']... [--allowlist FILE] [--lease FILE]
                     [--check-timeout SEC] [--since-now]

Options:
  --bus PATH          Bus file to follow (default: ./AGENT_BUS.md).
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
  --lease FILE        Coordinator lease (default: <bus dir>/status/coordinator.lease).
  --peer-comms PATH   Peer control-plane JSONL (peer_comms.jsonl) to follow.
                      New messages print: PEER: <id> <from> -> <to> | <type> <summary>
                      (redacted if a field matches a secret pattern).
  --since-now         With no state yet, start at the current end of the bus
                      instead of reporting every existing header.
  -h, --help          Show this help.

Output prefixes: "BUS: ", "SECRET? ", "CHECK-FAIL ", "LEASE ", "PEER: ".
The --state file is refused if it resolves to the same path as --bus or
--peer-comms. Seen bus entries, secret hits and peer messages are content-hashed
in the state file (hashes only) so a truncated or rewritten log is not re-emitted.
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
    --bus|--state|--interval|--check|--allowlist|--lease|--check-timeout|--peer-comms)
      [[ $# -ge 2 ]] || die_usage "$1 requires a value"
      case "$1" in
        --bus) BUS="$2" ;;
        --state) STATE="$2" ;;
        --interval) INTERVAL="$2" ;;
        --check) CHECKS+=("$2") ;;
        --allowlist) ALLOWLIST="$2" ;;
        --lease) LEASE="$2" ;;
        --check-timeout) CHECK_TIMEOUT="$2" ;;
        --peer-comms) PEER_COMMS="$2" ;;
      esac
      shift 2 ;;
    *) die_usage "Unknown argument: $1" ;;
  esac
done

[[ "$INTERVAL" =~ ^[0-9]+$ && "$INTERVAL" -ge 1 ]] || die_usage "--interval must be a positive integer"
[[ "$CHECK_TIMEOUT" =~ ^[0-9]+$ && "$CHECK_TIMEOUT" -ge 1 ]] || die_usage "--check-timeout must be a positive integer"
[[ -n "$LEASE" ]] || LEASE="$(dirname "$BUS")/status/coordinator.lease"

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

# The state file must never alias the bus or the peer-comms file: a watcher that
# wrote its offsets over the log it watches would corrupt the log.
STATE_CANON="$(canon_path "$STATE")"
if [[ "$STATE_CANON" == "$(canon_path "$BUS")" ]]; then
  die_usage "--state must not be the same path as --bus ($STATE)"
fi
if [[ -n "$PEER_COMMS" && "$STATE_CANON" == "$(canon_path "$PEER_COMMS")" ]]; then
  die_usage "--state must not be the same path as --peer-comms ($STATE)"
fi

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
scan_secrets() { # $1=file $2=label $3=line-number base
  local file="$1" label="$2" base="$3" entry name flags re gflags hits l lnum match value sh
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
      sh="$(printf '%s\n%s' "$name" "$match" | content_hash)"
      if seen_has "$S_SEEN_SEC" "$sh"; then
        # Already reported; still record the line for header redaction.
        echo "$lnum" >> "$WORK_DIR/hitlines"
        continue
      fi
      seen_add S_SEEN_SEC "$sh"
      echo "SECRET? ${label}:$((lnum + base)) ${name}"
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

# ---------------------------- state (key=value) ------------------------------
# Plain variables (no associative arrays) so this runs on bash 3.2 as well.
# Seen-hash sets are stored as a single space-separated token list per key; only
# hashes/counters live in the state file — never raw log lines or secret text.
S_OFFSET=""; S_OFFSET_HASH=""; S_LEASE_ID=""; S_LEASE_WARNED=""
S_SEEN_BUS=""; S_SEEN_SEC=""; S_SEEN_PEER=""; S_STREAKS=""; S_PEER_OFFSET=""; S_PEER_OFFSET_HASH=""
read_state() {
  S_OFFSET=""; S_OFFSET_HASH=""; S_LEASE_ID=""; S_LEASE_WARNED=""
  S_SEEN_BUS=""; S_SEEN_SEC=""; S_SEEN_PEER=""; S_STREAKS=""; S_PEER_OFFSET=""; S_PEER_OFFSET_HASH=""
  [[ -f "$STATE" ]] || return 0
  local k v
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
      streaks) S_STREAKS="$v" ;;
      peer_offset) S_PEER_OFFSET="$v" ;;
      peer_offset_hash) S_PEER_OFFSET_HASH="$v" ;;
    esac
  done < "$STATE"
}
write_state() {
  local dir tmp
  dir="$(dirname "$STATE")"
  mkdir -p "$dir" 2>/dev/null || { echo "[WARN] cannot create $dir" >&2; return 0; }
  tmp="$(mktemp "$dir/.watch.state.XXXXXX")" || return 0
  {
    printf 'offset=%s\noffset_hash=%s\nlease_id=%s\nlease_warned=%s\n' \
      "$S_OFFSET" "$S_OFFSET_HASH" "$S_LEASE_ID" "$S_LEASE_WARNED"
    printf 'seen_bus=%s\nseen_sec=%s\nseen_peer=%s\nstreaks=%s\n' \
      "$S_SEEN_BUS" "$S_SEEN_SEC" "$S_SEEN_PEER" "$S_STREAKS"
    printf 'peer_offset=%s\npeer_offset_hash=%s\n' \
      "$S_PEER_OFFSET" "$S_PEER_OFFSET_HASH"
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
check_bus() {
  if [[ ! -f "$BUS" ]]; then
    echo "[WARN] bus not found: $BUS" >&2
    return 0
  fi
  local total offset start new hdr lnum text
  total="$(wc -l < "$BUS" | tr -d ' ')"
  # Count a final line without trailing newline too.
  if [[ -s "$BUS" && -n "$(tail -c 1 "$BUS")" ]]; then total=$((total + 1)); fi

  if [[ -z "$S_OFFSET" ]]; then
    if [[ "$SINCE_NOW" == true ]]; then
      S_OFFSET="$total"; S_OFFSET_HASH="$( [[ $total -gt 0 ]] && prefix_hash "$BUS" "$total" )"
      return 0
    fi
    offset=0
  else
    offset="$S_OFFSET"
    [[ "$offset" =~ ^[0-9]+$ ]] || offset=0
    if (( offset > total )); then
      echo "BUS: (bus shrank from $offset to $total lines; rescanning from the top)"
      offset=0
    elif (( offset > 0 )) && [[ "$(prefix_hash "$BUS" "$offset")" != "$S_OFFSET_HASH" ]]; then
      echo "BUS: (bus rewritten within its first $offset lines; rescanning from the top)"
      offset=0
    fi
  fi

  if (( total > offset )); then
    start=$((offset + 1))
    new="$WORK_DIR/new"
    tail -n "+$start" "$BUS" > "$new"
    : > "$WORK_DIR/hitlines"
    scan_secrets "$new" "$BUS" "$offset"
    hdr="$(grep -nE '^### \[[0-9]{4}-' "$new" || true)"
    if [[ -n "$hdr" ]]; then
      local hh
      while IFS= read -r l; do
        lnum="${l%%:*}"; text="${l#*:}"; text="${text#\#\#\# }"
        # Dedup on the raw header text so a rewrite/truncation that forces a
        # rescan never re-emits a header already reported. Only the hash is kept.
        hh="$(printf '%s' "$text" | content_hash)"
        if seen_has "$S_SEEN_BUS" "$hh"; then
          continue
        fi
        seen_add S_SEEN_BUS "$hh"
        if grep -qx "$lnum" "$WORK_DIR/hitlines"; then
          echo "BUS: <header at line $((lnum + offset)) redacted: possible secret>"
        else
          echo "BUS: ${text:0:240}"
        fi
      done <<< "$hdr"
    fi
  fi
  S_OFFSET="$total"
  S_OFFSET_HASH="$( (( total > 0 )) && prefix_hash "$BUS" "$total" )"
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
  while (p <= len) {
    p = skip_ws(s, p)
    if (p > len) break
    c = substr(s, p, 1)
    if (c == "]") { g_pos = p + 1; return csv }
    if (c == ",") { p++; continue }
    if (c == "\"") {
      elem = parse_str(s, p)
      p = g_pos
      count++
      csv = (count == 1) ? elem : (csv "," elem)
    } else {
      skip_val(s, p)
      p = g_pos
    }
  }
  g_pos = p
  return csv
}
function parse_obj(s,   len, p, c, k, v) {
  delete fields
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
{
  if (!parse_obj($0)) next
  if (ENVIRON["AO_MODE"] == "field") {
    k = ENVIRON["AO_KEY"]
    if (k in fields) printf "%s\n", fields[k]
    exit
  }
  printf "%s\n%s\n%s\n%s\n%s\n",
    clean_line(fields["id"]),
    clean_line(fields["from"]),
    clean_line(fields["to"]),
    clean_line(fields["type"]),
    clean_line(fields["summary"])
  exit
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

check_peer_comms() {
  [[ -n "$PEER_COMMS" ]] || return 0
  [[ -f "$PEER_COMMS" ]] || return 0
  local total offset start new line hh id from to type summary raw
  total="$(wc -l < "$PEER_COMMS" | tr -d ' ')"
  if [[ -s "$PEER_COMMS" && -n "$(tail -c 1 "$PEER_COMMS")" ]]; then total=$((total + 1)); fi

  offset="$S_PEER_OFFSET"
  [[ "$offset" =~ ^[0-9]+$ ]] || offset=0
  if (( offset > total )); then
    offset=0
  elif (( offset > 0 )) && [[ "$(prefix_hash "$PEER_COMMS" "$offset")" != "$S_PEER_OFFSET_HASH" ]]; then
    offset=0
  fi

  if (( total > offset )); then
    start=$((offset + 1))
    new="$WORK_DIR/peernew"
    tail -n "+$start" "$PEER_COMMS" > "$new"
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
        printf 'PEER: <redacted id: possible secret>\n'
      elif has_secret "$raw" || has_secret "$line"; then
        printf 'PEER: %s <redacted: possible secret>\n' "${id:-<unknown>}"
      else
        printf 'PEER: %s %s -> %s | %s %s\n' "$id" "$from" "$to" "$type" "$summary"
      fi
    done < "$new"
  fi
  S_PEER_OFFSET="$total"
  S_PEER_OFFSET_HASH="$( (( total > 0 )) && prefix_hash "$PEER_COMMS" "$total" )"
}

run_pass() {
  read_state
  load_allowlist
  check_bus
  check_peer_comms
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
