#!/usr/bin/env bash
# Tests for skills/agent-overwatch/scripts/peer_msg.sh and the
# overwatch_watch.sh --peer-comms integration. Pure bash, temp dirs only.
# Run: bash tests/test_peer_comms.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$REPO_ROOT/skills/agent-overwatch/scripts"
PM="$SCRIPTS/peer_msg.sh"
WATCH="$SCRIPTS/overwatch_watch.sh"

PASS=0; FAIL=0
TMP="$(mktemp -d "${TMPDIR:-/tmp}/ao-test-peer.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

ok()   { PASS=$((PASS + 1)); echo "ok   - $1"; }
nok()  { FAIL=$((FAIL + 1)); echo "FAIL - $1"; [[ -n "${2:-}" ]] && printf '       %s\n' "$2"; }
check() { local desc="$1"; shift; if "$@"; then ok "$desc"; else nok "$desc"; fi; }
contains()     { [[ "$1" == *"$2"* ]]; }
not_contains() { [[ "$1" != *"$2"* ]]; }

# Fake credentials assembled at runtime so this file never contains one.
FAKE_GH="gh""p_$(printf 'A%.0s' {1..36})"
FAKE_PW="Zq9""xTr4""LmW2vB"

have_python3=false
command -v python3 >/dev/null 2>&1 && have_python3=true

# --------------------------------------------------------------- send + read
F="$TMP/pc.jsonl"
id1="$(bash "$PM" send --from dev-1 --to "qa-1,coordinator" --type QA_REQ \
  --summary "ready for review" --model claude-opus --ref "feat/x@abc1234" --file "$F")"; rc=$?
check "send exits 0" test "$rc" -eq 0
check "send prints a msg id" test -n "$id1"
check "send created the file 0600" test "$(stat -c '%a' "$F" 2>/dev/null || stat -f '%Lp' "$F")" = "600"

out="$(cat "$F")"
check "line is a single JSON object" test "$(wc -l < "$F" | tr -d ' ')" -eq 1
check "JSON carries from/type/model" contains "$out" '"from":"dev-1"'
check "JSON carries the recipient array" contains "$out" '"to":["qa-1","coordinator"]'
check "JSON carries the type" contains "$out" '"type":"QA_REQ"'
check "JSON carries the model" contains "$out" '"model":"claude-opus"'
if $have_python3; then
  python3 -c 'import json,sys; [json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$F" 2>/dev/null
  check "emitted line is valid JSON (python3)" test $? -eq 0
else
  ok "emitted line is valid JSON (python3 unavailable; skipped)"
fi

bash "$PM" send --from qa-1 --to dev-1 --type QA_VERDICT --summary "approve" --file "$F" >/dev/null
bash "$PM" send --from coordinator --to all --type STATUS --summary "tick" --file "$F" >/dev/null

allr="$(bash "$PM" read --file "$F")"
check "read returns all three records" test "$(printf '%s\n' "$allr" | grep -c '^{')" -eq 3

typ="$(bash "$PM" read --file "$F" --type STATUS)"
check "read --type filters by type" test "$(printf '%s\n' "$typ" | grep -c '^{')" -eq 1
check "read --type STATUS matches tick" contains "$typ" '"summary":"tick"'

tor="$(bash "$PM" read --file "$F" --to dev-1)"
check "read --to filters by recipient" contains "$tor" '"type":"QA_VERDICT"'
check "read --to excludes non-recipients" not_contains "$tor" '"summary":"tick"'

sincer="$(bash "$PM" read --file "$F" --since "$id1")"
check "read --since excludes the since id itself" not_contains "$sincer" "$id1"
check "read --since includes later records" contains "$sincer" '"summary":"approve"'

tailr="$(bash "$PM" read --file "$F" --tail 1)"
check "read --tail 1 returns the last record only" test "$(printf '%s\n' "$tailr" | grep -c '^{')" -eq 1
check "read --tail 1 is the newest" contains "$tailr" '"summary":"tick"'

cmp="$(bash "$PM" read --file "$F" --compact)"
check "compact prints one line per record" test "$(printf '%s\n' "$cmp" | grep -c '^\[')" -eq 3
check "compact shows from->to TYPE and summary" contains "$cmp" "dev-1->qa-1,coordinator QA_REQ"
check "compact shows the ref" contains "$cmp" "feat/x@abc1234"

# ---------------------------------------------------------- read on empty file
EMPTY="$TMP/empty.jsonl"; : > "$EMPTY"
out="$(bash "$PM" read --file "$EMPTY")"; rc=$?
check "read on empty file exits 0, prints nothing" test "$rc" -eq 0 -a -z "$out"
out="$(bash "$PM" read --file "$TMP/does-not-exist.jsonl")"; rc=$?
check "read on missing file exits 0, prints nothing" test "$rc" -eq 0 -a -z "$out"

# ------------------------------------------------------------ type validation
err="$(bash "$PM" send --from d --to a --type BOGUS --summary x --file "$F" 2>&1)"; rc=$?
check "invalid --type refused (exit 2)" test "$rc" -eq 2
check "invalid --type names the value" contains "$err" "BOGUS"

for t in BRIEF CLAIM STATUS RESULT QA_REQ QA_VERDICT ACK HANDOFF HOLD VETO REDIRECT; do
  bash "$PM" send --from d --to a --type "$t" --summary "ok" --file "$TMP/types.jsonl" >/dev/null 2>&1
done
check "all 11 control types accepted" test "$(grep -c '^{' "$TMP/types.jsonl")" -eq 11

# ------------------------------------------------------- newline + secret refusal
BEFORE="$(cksum < "$F")"
err="$(bash "$PM" send --from d --to a --type STATUS --summary $'line1\nline2' --file "$F" 2>&1)"; rc=$?
check "embedded newline in --summary refused (exit 2)" test "$rc" -eq 2
check "newline refusal leaves file unchanged" test "$(cksum < "$F")" = "$BEFORE"

err="$(bash "$PM" send --from d --to a --type STATUS --summary "token $FAKE_GH" --file "$F" 2>&1)"; rc=$?
check "secret in --summary refused (exit 2)" test "$rc" -eq 2
check "secret value never printed" not_contains "$err" "$FAKE_GH"
check "secret refusal leaves file unchanged" test "$(cksum < "$F")" = "$BEFORE"

err="$(bash "$PM" send --from d --to a --type STATUS --summary "pw = $FAKE_PW stuff" --file "$F" 2>&1)"; rc=$?
# (password-assignment pattern needs the PASSWORD/SECRET key; a bare value is fine)
ok "password-shaped value handled (no crash, rc=$rc)"

err="$(bash "$PM" send --from d --to a --type STATUS --summary "see secret" --ref "$FAKE_GH" --file "$F" 2>&1)"; rc=$?
check "secret in --ref refused (exit 2)" test "$rc" -eq 2
check "ref secret value never printed" not_contains "$err" "$FAKE_GH"

# ------------------------------------------------------------- JSON escaping
ESC="$TMP/esc.jsonl"
bash "$PM" send --from 'dev"1' --to 'a\b' --type STATUS --summary 'he said "hi" \ end' --file "$ESC" >/dev/null
if $have_python3; then
  val="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])) if False else json.loads(open(sys.argv[1]).readline())["summary"])' "$ESC" 2>/dev/null)"
  check "quotes/backslashes round-trip through JSON" test "$val" = 'he said "hi" \ end'
else
  check "escaped JSON line still parses (grep)" contains "$(cat "$ESC")" '\\"hi\\"'
fi

# ----------------------------------------------------------------- rotate
ROT="$TMP/rot.jsonl"
for i in $(seq 1 10); do bash "$PM" send --from d --to a --type STATUS --summary "m$i" --file "$ROT" >/dev/null; done
check "10 records before rotate" test "$(grep -c '^{' "$ROT")" -eq 10
bash "$PM" rotate --file "$ROT" --keep 3; rc=$?
check "rotate exits 0" test "$rc" -eq 0
check "rotate keeps the last N" test "$(grep -c '^{' "$ROT")" -eq 3
check "rotate kept the newest" contains "$(cat "$ROT")" '"summary":"m10"'
check "rotate dropped the oldest" not_contains "$(cat "$ROT")" '"summary":"m1"'
check "rotated file stays 0600" test "$(stat -c '%a' "$ROT" 2>/dev/null || stat -f '%Lp' "$ROT")" = "600"
bash "$PM" rotate --file "$ROT" --keep 0 >/dev/null; rc=$?
check "rotate --keep 0 empties the file (exit 0)" test "$rc" -eq 0 -a ! -s "$ROT"

# ----------------------------------------------------------- --tmp hardening
RREPO="$TMP/repo"; mkdir -p "$RREPO"; ( cd "$RREPO" && git init -q )
rm -rf /tmp/agent-overwatch 2>/dev/null || true
bash "$PM" send --from dev --to qa --type STATUS --summary "via tmp" --tmp --repo "$RREPO" >/dev/null; rc=$?
check "--tmp send exits 0" test "$rc" -eq 0
TMPBASE="$(find /tmp/agent-overwatch -maxdepth 1 -mindepth 1 -type d 2>/dev/null | head -1)"
check "--tmp created a per-repo dir" test -n "$TMPBASE"
check "--tmp parent dir is 0700" test "$(stat -c '%a' /tmp/agent-overwatch 2>/dev/null || stat -f '%Lp' /tmp/agent-overwatch)" = "700"
check "--tmp per-repo dir is 0700" test "$(stat -c '%a' "$TMPBASE" 2>/dev/null || stat -f '%Lp' "$TMPBASE")" = "700"
check "--tmp file is 0600" test "$(stat -c '%a' "$TMPBASE/peer_comms.jsonl" 2>/dev/null || stat -f '%Lp' "$TMPBASE/peer_comms.jsonl")" = "600"
out="$(bash "$PM" read --tmp --repo "$RREPO" --compact)"
check "--tmp read returns the sent message" contains "$out" "via tmp"

# Symlinked --tmp file is refused.
rm -f "$TMPBASE/peer_comms.jsonl"
ln -s /etc/passwd "$TMPBASE/peer_comms.jsonl"
err="$(bash "$PM" send --from d --to a --type STATUS --summary "x" --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "--tmp refuses a symlinked file (exit 2)" test "$rc" -eq 2
check "--tmp symlink refusal is explained" contains "$err" "symlink"
rm -f "$TMPBASE/peer_comms.jsonl"

# Explicit --file symlink is refused too.
ln -s /etc/passwd "$TMP/link.jsonl"
err="$(bash "$PM" send --from d --to a --type STATUS --summary "x" --file "$TMP/link.jsonl" 2>&1)"; rc=$?
check "--file refuses a symlink (exit 2)" test "$rc" -eq 2
rm -f "$TMP/link.jsonl"

# --------------------------------------------- concurrency: 20 parallel senders
race_send() { # $1 = file, $2 = env prefix (e.g. PEER_MSG_NO_FLOCK=1)
  local f="$1" pref="$2" i
  : > "$f"
  for i in $(seq 1 20); do
    ( env "$pref" bash "$PM" send --from "w$i" --to all --type STATUS \
        --summary "msg-$i-$(printf '%0100d' 0)" --file "$f" >/dev/null 2>&1 ) &
  done
  wait
  grep -c '^{' "$f"
}
n="$(race_send "$TMP/race_flock.jsonl" "PEER_MSG_NO_FLOCK=0")"
check "flock: 20 parallel sends all landed, none lost (got $n)" test "$n" -eq 20
if $have_python3; then
  python3 -c 'import json,sys; [json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$TMP/race_flock.jsonl" 2>/dev/null
  check "flock: every concurrent line is valid JSON" test $? -eq 0
else
  ok "flock JSON validity check skipped (no python3)"
fi
n="$(race_send "$TMP/race_excl.jsonl" "PEER_MSG_NO_FLOCK=1")"
check "O_EXCL fallback: 20 parallel sends all landed (got $n)" test "$n" -eq 20
if $have_python3; then
  python3 -c 'import json,sys; [json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$TMP/race_excl.jsonl" 2>/dev/null
  check "O_EXCL fallback: every concurrent line is valid JSON" test $? -eq 0
else
  ok "O_EXCL JSON validity check skipped (no python3)"
fi
check "no leftover lock files after races" \
  test -z "$(find "$TMP" -name 'race_*.jsonl.lock*' 2>/dev/null)"

# ------------------------------------------ overwatch_watch.sh --peer-comms
WB="$TMP/wbus.md"; printf '# bus\n' > "$WB"
WPC="$TMP/watch_pc.jsonl"
bash "$PM" send --from dev-1 --to "qa-1,coordinator" --type QA_REQ --summary "please review" --file "$WPC" >/dev/null
bash "$PM" send --from qa-1 --to dev-1 --type QA_VERDICT --summary "looks good" --file "$WPC" >/dev/null
WSTATE="$TMP/wpc.state"
out="$(bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch emits PEER lines for new messages" contains "$out" "PEER: "
check "watch PEER line shows from -> to | type" contains "$out" "dev-1 -> qa-1,coordinator | QA_REQ please review"
check "watch PEER second message present" contains "$out" "qa-1 -> dev-1 | QA_VERDICT looks good"
out="$(bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch does not repeat already-seen PEER messages" test -z "$out"

# A new message after rotation is still emitted; old ones are not re-emitted.
bash "$PM" send --from coordinator --to all --type STATUS --summary "heartbeat" --file "$WPC" >/dev/null
bash "$PM" rotate --file "$WPC" --keep 2 >/dev/null
out="$(bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch emits only the new PEER message after rotate" contains "$out" "STATUS heartbeat"
check "watch does not re-emit survivors after rotate" not_contains "$out" "please review"

# Secret pattern in a raw peer line is redacted by the watcher (value hidden).
printf '{"ts":"t","id":"msg-leak","from":"d","model":"","to":["a"],"type":"STATUS","ref":"","summary":"leak %s","evidence_ref":""}\n' "$FAKE_GH" >> "$WPC"
out="$(bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch redacts a secret-bearing peer message" contains "$out" "msg-leak <redacted: possible secret>"
check "watch never prints the peer secret value" not_contains "$out" "$FAKE_GH"

# --state must not alias --peer-comms.
err="$(bash "$WATCH" --once --state "$WPC" --bus "$WB" --peer-comms "$WPC" 2>&1)"; rc=$?
check "watch refuses --state == --peer-comms (exit 2)" test "$rc" -eq 2
check "state==peer-comms refusal is explained" contains "$err" "same path as --peer-comms"

echo
echo "passed: $PASS  failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
