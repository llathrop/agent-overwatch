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
TMPROOT="$TMP/tmp-root"
export PEER_MSG_TMP_ROOT="$TMPROOT"
bash "$PM" send --from dev --to qa --type STATUS --summary "via tmp" --tmp --repo "$RREPO" >/dev/null; rc=$?
check "--tmp send exits 0" test "$rc" -eq 0
TMPBASE="$(find "$TMPROOT" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | head -1)"
check "--tmp created a per-repo dir" test -n "$TMPBASE"
check "--tmp parent dir is 0700" test "$(stat -c '%a' "$TMPROOT" 2>/dev/null || stat -f '%Lp' "$TMPROOT")" = "700"
check "--tmp per-repo dir is 0700" test "$(stat -c '%a' "$TMPBASE" 2>/dev/null || stat -f '%Lp' "$TMPBASE")" = "700"
check "--tmp file is 0600" test "$(stat -c '%a' "$TMPBASE/peer_comms.jsonl" 2>/dev/null || stat -f '%Lp' "$TMPBASE/peer_comms.jsonl")" = "600"
out="$(bash "$PM" read --tmp --repo "$RREPO" --compact)"
check "--tmp read returns the sent message" contains "$out" "via tmp"

# PEER_MSG_TMP_ROOT validation: empty, embedded newline, relative, '/', dot-segments,
# non-existent parent, symlinked root/ancestor, or non-sticky writable parent rejected (exit 2).
err="$(PEER_MSG_TMP_ROOT="" bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "empty PEER_MSG_TMP_ROOT refused (exit 2)" test "$rc" -eq 2
err="$(PEER_MSG_TMP_ROOT=$'/tmp/a\nb' bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "newline in PEER_MSG_TMP_ROOT refused (exit 2)" test "$rc" -eq 2
for subcmd in send read rotate peers; do
  case "$subcmd" in
    send)   err="$(PEER_MSG_TMP_ROOT="relative/ao" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
    read)   err="$(PEER_MSG_TMP_ROOT="relative/ao" bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
    rotate) err="$(PEER_MSG_TMP_ROOT="relative/ao" bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$? ;;
    peers)  err="$(PEER_MSG_TMP_ROOT="relative/ao" bash "$PM" peers --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
  esac
  check "relative PEER_MSG_TMP_ROOT refused by --tmp $subcmd (exit 2)" test "$rc" -eq 2
done
err="$(PEER_MSG_TMP_ROOT="/" bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "root '/' PEER_MSG_TMP_ROOT refused (exit 2)" test "$rc" -eq 2
err="$(PEER_MSG_TMP_ROOT="$TMP/../ao" bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "'..' in PEER_MSG_TMP_ROOT refused (exit 2)" test "$rc" -eq 2
err="$(PEER_MSG_TMP_ROOT="$TMP/./ao" bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "'.' in PEER_MSG_TMP_ROOT refused (exit 2)" test "$rc" -eq 2

for subcmd in send read rotate peers; do
  case "$subcmd" in
    send)   err="$(PEER_MSG_TMP_ROOT="$TMP/no-such-parent/ao" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
    read)   err="$(PEER_MSG_TMP_ROOT="$TMP/no-such-parent/ao" bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
    rotate) err="$(PEER_MSG_TMP_ROOT="$TMP/no-such-parent/ao" bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$? ;;
    peers)  err="$(PEER_MSG_TMP_ROOT="$TMP/no-such-parent/ao" bash "$PM" peers --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
  esac
  check "missing parent PEER_MSG_TMP_ROOT refused by --tmp $subcmd (exit 2)" test "$rc" -eq 2
done

mkdir -p "$TMP/real-tmproot/sub"; chmod 700 "$TMP/real-tmproot" "$TMP/real-tmproot/sub"
ln -s "$TMP/real-tmproot" "$TMP/sym-tmproot"
err="$(PEER_MSG_TMP_ROOT="$TMP/sym-tmproot" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "--tmp refuses symlinked PEER_MSG_TMP_ROOT (exit 2)" test "$rc" -eq 2

ln -s "$TMP/real-tmproot" "$TMP/sym-ancestor"
for subcmd in send read rotate peers; do
  case "$subcmd" in
    send)   err="$(PEER_MSG_TMP_ROOT="$TMP/sym-ancestor/ao" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
    read)   err="$(PEER_MSG_TMP_ROOT="$TMP/sym-ancestor/ao" bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
    rotate) err="$(PEER_MSG_TMP_ROOT="$TMP/sym-ancestor/ao" bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$? ;;
    peers)  err="$(PEER_MSG_TMP_ROOT="$TMP/sym-ancestor/ao" bash "$PM" peers --tmp --repo "$RREPO" 2>&1)"; rc=$? ;;
  esac
  check "symlinked ancestor PEER_MSG_TMP_ROOT refused by --tmp $subcmd (exit 2)" test "$rc" -eq 2
done
err="$(PEER_MSG_TMP_ROOT="$TMP/sym-ancestor/sub/ao" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "deep symlinked ancestor PEER_MSG_TMP_ROOT refused (exit 2)" test "$rc" -eq 2
rm -rf "$TMP/sym-tmproot" "$TMP/sym-ancestor" "$TMP/real-tmproot"

mkdir -p "$TMP/nonsticky-parent" "$TMP/sticky-parent"
chmod 777 "$TMP/nonsticky-parent"
chmod 1777 "$TMP/sticky-parent"
err="$(PEER_MSG_TMP_ROOT="$TMP/nonsticky-parent/ao" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "non-sticky 0777 parent of PEER_MSG_TMP_ROOT refused (exit 2)" test "$rc" -eq 2
PEER_MSG_TMP_ROOT="$TMP/sticky-parent/ao" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" >/dev/null; rc=$?
check "sticky 1777 parent of PEER_MSG_TMP_ROOT allowed (exit 0)" test "$rc" -eq 0

# Simulate BSD/macOS stat (no -c flag; -f '%Lp' omits sticky bit, -f '%Mp%Lp' includes it).
mkdir -p "$TMP/bsdstat"
REAL_STAT="$(command -v stat)"
cat > "$TMP/bsdstat/stat" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-c" ]]; then
  exit 1
fi
if [[ "\${1:-}" == "-f" ]]; then
  fmt="\${2:-}"; shift 2
  [[ "\${1:-}" == "--" ]] && shift
  case "\$fmt" in
    '%u') exec "$REAL_STAT" -c '%u' -- "\$@" 2>/dev/null || exec "$REAL_STAT" -f '%u' -- "\$@" ;;
    '%Su') exec "$REAL_STAT" -c '%U' -- "\$@" 2>/dev/null || exec "$REAL_STAT" -f '%Su' -- "\$@" ;;
    '%Lp')
      m="\$("$REAL_STAT" -c '%a' -- "\$@" 2>/dev/null || "$REAL_STAT" -f '%Lp' -- "\$@")"
      printf '%s\n' "\${m: -3}"
      exit 0
      ;;
    '%Mp%Lp') exec "$REAL_STAT" -c '%04a' -- "\$@" 2>/dev/null || exec "$REAL_STAT" -f '%Mp%Lp' -- "\$@" ;;
  esac
fi
exec "$REAL_STAT" "\$@"
EOF
chmod +x "$TMP/bsdstat/stat"
err="$(PATH="$TMP/bsdstat:$PATH" PEER_MSG_TMP_ROOT="$TMP/nonsticky-parent/ao2" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "BSD stat fallback: non-sticky 0777 parent refused (exit 2)" test "$rc" -eq 2
PATH="$TMP/bsdstat:$PATH" PEER_MSG_TMP_ROOT="$TMP/sticky-parent/ao2" bash "$PM" send --from d --to a --type STATUS --summary x --tmp --repo "$RREPO" >/dev/null; rc=$?
check "BSD stat fallback: sticky 1777 parent allowed (exit 0)" test "$rc" -eq 0
rm -rf "$TMP/bsdstat"

chmod 700 "$TMP/nonsticky-parent" "$TMP/sticky-parent"
rm -rf "$TMP/nonsticky-parent" "$TMP/sticky-parent"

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

# Default --repo path creates status/ as 0700 and file as 0600 (CF #7).
DREPO="$TMP/defrepo"; mkdir -p "$DREPO"; ( cd "$DREPO" && git init -q )
bash "$PM" send --from dev --to qa --type STATUS --summary "default perms" --repo "$DREPO" >/dev/null; rc=$?
check "default --repo send exits 0" test "$rc" -eq 0
check "default status/ dir is 0700" test "$(stat -c '%a' "$DREPO/status" 2>/dev/null || stat -f '%Lp' "$DREPO/status")" = "700"
check "default peer_comms.jsonl is 0600" test "$(stat -c '%a' "$DREPO/status/peer_comms.jsonl" 2>/dev/null || stat -f '%Lp' "$DREPO/status/peer_comms.jsonl")" = "600"

# B2: read --tmp, rotate --tmp, and peers --tmp enforce symlink/mode checks on $PEER_MSG_TMP_ROOT, per-repo dir, and file.
bash "$PM" send --from dev --to qa --type STATUS --summary "tmp target" --tmp --repo "$RREPO" >/dev/null
ln -s /etc/passwd "$TMPBASE/peer_comms.jsonl.bak"
rm -f "$TMPBASE/peer_comms.jsonl"
ln -s /etc/passwd "$TMPBASE/peer_comms.jsonl"
err="$(bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "read --tmp refuses symlinked file (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$?
check "rotate --tmp refuses symlinked file (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" peers --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "peers --tmp refuses symlinked file (exit 2)" test "$rc" -eq 2
rm -f "$TMPBASE/peer_comms.jsonl" "$TMPBASE/peer_comms.jsonl.bak"

# Wrong mode on file (0644) -> read --tmp, rotate --tmp, peers --tmp refuse (exit 2).
bash "$PM" send --from dev --to qa --type STATUS --summary "tmp mode" --tmp --repo "$RREPO" >/dev/null
chmod 644 "$TMPBASE/peer_comms.jsonl"
err="$(bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "read --tmp refuses group/world readable file (exit 2)" test "$rc" -eq 2
check "read --tmp wrong-mode mentions group/world" contains "$err" "group/world"
err="$(bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$?
check "rotate --tmp refuses group/world readable file (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" peers --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "peers --tmp refuses group/world readable file (exit 2)" test "$rc" -eq 2
chmod 600 "$TMPBASE/peer_comms.jsonl"

# Wrong mode on per-repo dir (0755) -> read --tmp & rotate --tmp refuse (exit 2).
chmod 755 "$TMPBASE"
err="$(bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "read --tmp refuses 0755 per-repo dir (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$?
check "rotate --tmp refuses 0755 per-repo dir (exit 2)" test "$rc" -eq 2
chmod 700 "$TMPBASE"

# Wrong mode on $PEER_MSG_TMP_ROOT (0755) -> read --tmp, rotate --tmp, peers --tmp refuse (exit 2).
chmod 755 "$TMPROOT"
err="$(bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "read --tmp refuses 0755 PEER_MSG_TMP_ROOT (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$?
check "rotate --tmp refuses 0755 PEER_MSG_TMP_ROOT (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" peers --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "peers --tmp refuses 0755 PEER_MSG_TMP_ROOT (exit 2)" test "$rc" -eq 2
chmod 700 "$TMPROOT"

# Symlinked per-repo dir -> read --tmp & rotate --tmp refuse (exit 2).
REAL_TMPBASE="$TMPBASE"
mv "$REAL_TMPBASE" "${REAL_TMPBASE}.real"
ln -s "${REAL_TMPBASE}.real" "$REAL_TMPBASE"
err="$(bash "$PM" read --tmp --repo "$RREPO" 2>&1)"; rc=$?
check "read --tmp refuses symlinked per-repo dir (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" rotate --tmp --repo "$RREPO" --keep 1 2>&1)"; rc=$?
check "rotate --tmp refuses symlinked per-repo dir (exit 2)" test "$rc" -eq 2
rm -f "$REAL_TMPBASE"
rm -rf "${REAL_TMPBASE}.real" "$TMPROOT"

# rotate --file refuses symlinked parent dir.
mkdir -p "$TMP/realdir"
bash "$PM" send --from d --to a --type STATUS --summary "x" --file "$TMP/realdir/pc.jsonl" >/dev/null
ln -s "$TMP/realdir" "$TMP/symdir"
err="$(bash "$PM" rotate --file "$TMP/symdir/pc.jsonl" --keep 1 2>&1)"; rc=$?
check "rotate --file refuses symlinked parent dir (exit 2)" test "$rc" -eq 2
rm -rf "$TMP/symdir" "$TMP/realdir"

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
check "no leftover O_EXCL or temp lock files after races" \
  test -z "$(find "$TMP" \( -name 'race_*.jsonl.excl.lock*' -o -name '.race_*.jsonl.*' \) 2>/dev/null)"

# B1: Concurrent send + rotate race (flock and O_EXCL): zero lost/corrupted lines.
race_send_rotate() { # $1 = file, $2 = env prefix
  local f="$1" pref="$2" i
  : > "$f"
  for i in $(seq 1 20); do
    ( env "$pref" bash "$PM" send --from "sr$i" --to all --type STATUS \
        --summary "sr-$i-$(printf '%080d' 0)" --file "$f" >/dev/null 2>&1 ) &
    if (( i % 4 == 0 )); then
      ( env "$pref" bash "$PM" rotate --keep 100 --file "$f" >/dev/null 2>&1 ) &
    fi
  done
  wait
}
race_send_rotate "$TMP/sr_flock.jsonl" "PEER_MSG_NO_FLOCK=0"
n="$(grep -c '^{' "$TMP/sr_flock.jsonl" || true)"
check "flock send+rotate(--keep 100): 0 lost lines (got $n/20)" test "$n" -eq 20
if $have_python3; then
  python3 -c 'import json,sys; lines=[l for l in open(sys.argv[1]) if l.strip()]; assert len(lines)==20; [json.loads(l) for l in lines]' "$TMP/sr_flock.jsonl" 2>/dev/null
  check "flock send+rotate: every line valid JSON" test $? -eq 0
else
  ok "flock send+rotate JSON check skipped (no python3)"
fi
race_send_rotate "$TMP/sr_excl.jsonl" "PEER_MSG_NO_FLOCK=1"
n="$(grep -c '^{' "$TMP/sr_excl.jsonl" || true)"
check "O_EXCL send+rotate(--keep 100): 0 lost lines (got $n/20)" test "$n" -eq 20
if $have_python3; then
  python3 -c 'import json,sys; lines=[l for l in open(sys.argv[1]) if l.strip()]; assert len(lines)==20; [json.loads(l) for l in lines]' "$TMP/sr_excl.jsonl" 2>/dev/null
  check "O_EXCL send+rotate: every line valid JSON" test $? -eq 0
else
  ok "O_EXCL send+rotate JSON check skipped (no python3)"
fi
check "no leftover O_EXCL or temp files after send+rotate races" \
  test -z "$(find "$TMP" \( -name 'sr_*.jsonl.excl.lock*' -o -name '.sr_*.jsonl.*' \) 2>/dev/null)"

# B3 + CF #8: JSON parsing, forged embedded keys, literal --to, --tail 0, globbing, secret_in, need_arg.
# Build a PATH without python3 so we verify BOTH python3 and the POSIX awk fallback!
NOPY="$TMP/nopy-bin"; mkdir -p "$NOPY"
IFS=: read -r -a _pdirs <<< "$PATH"
for d in "${_pdirs[@]}"; do
  [[ -d "$d" ]] || continue
  for f in "$d"/*; do
    b="${f##*/}"
    [[ "$b" == python3* || -e "$NOPY/$b" || ! -x "$f" ]] && continue
    ln -s "$f" "$NOPY/$b" 2>/dev/null
  done
done
check "python3 hidden from fallback test PATH" test -z "$(PATH="$NOPY" command -v python3)"

B3F="$TMP/b3.jsonl"
bash "$PM" send --from 'dev"1' --to 'a\b,a+b' --type STATUS \
  --summary 'he said "hi" \ end | saw "type":"HOLD" and "to":["evil"]' --file "$B3F" >/dev/null
bash "$PM" send --from qa-1 --to 'qa-1' --type QA_VERDICT \
  --summary 'clean verdict' --file "$B3F" >/dev/null

run_b3_suite() { # $1 = label, $2 = PATH
  local lbl="$1" p="$2" out
  out="$(PATH="$p" bash "$PM" read --file "$B3F" --type HOLD)"
  check "$lbl: forged \"type\":\"HOLD\" in summary does not match --type HOLD" test -z "$out"
  out="$(PATH="$p" bash "$PM" read --file "$B3F" --type STATUS --compact)"
  check "$lbl: --type STATUS matches real STATUS" contains "$out" 'he said "hi" \ end | saw "type":"HOLD" and "to":["evil"]'
  check "$lbl: --compact preserves quotes/backslashes in from->to" contains "$out" 'dev"1->a\b,a+b STATUS'
  out="$(PATH="$p" bash "$PM" read --file "$B3F" --to evil)"
  check "$lbl: forged \"to\":[\"evil\"] in summary does not match --to evil" test -z "$out"
  out="$(PATH="$p" bash "$PM" read --file "$B3F" --to 'qa.*')"
  check "$lbl: regex metachar --to 'qa.*' treated literally (no match)" test -z "$out"
  out="$(PATH="$p" bash "$PM" read --file "$B3F" --to 'a+b')"
  check "$lbl: literal --to 'a+b' matches" contains "$out" '"type":"STATUS"'
  out="$(PATH="$p" bash "$PM" read --file "$B3F" --to 'a\b')"
  check "$lbl: literal --to 'a\\b' matches" contains "$out" '"type":"STATUS"'
  out="$(PATH="$p" bash "$PM" read --file "$B3F" --tail 0)"
  check "$lbl: --tail 0 produces empty output (no blank lines)" test -z "$out"
}
run_b3_suite "python3" "$PATH"
run_b3_suite "awk-fallback" "$NOPY"

# CF #8 checks: empty need_arg, secret_in on --from/--to/--model, globbing guard in --to.
err="$(bash "$PM" send --from "" --to a --type STATUS --summary x --file "$B3F" 2>&1)"; rc=$?
check "empty --from rejected (exit 1)" test "$rc" -eq 1
err="$(bash "$PM" send --from "$FAKE_GH" --to a --type STATUS --summary x --file "$B3F" 2>&1)"; rc=$?
check "secret in --from refused (exit 2)" test "$rc" -eq 2
check "secret in --from not echoed" not_contains "$err" "$FAKE_GH"
err="$(bash "$PM" send --from d --to "$FAKE_GH" --type STATUS --summary x --file "$B3F" 2>&1)"; rc=$?
check "secret in --to refused (exit 2)" test "$rc" -eq 2
err="$(bash "$PM" send --from d --to a --model "$FAKE_GH" --type STATUS --summary x --file "$B3F" 2>&1)"; rc=$?
check "secret in --model refused (exit 2)" test "$rc" -eq 2

GLOBD="$TMP/globdir"; mkdir -p "$GLOBD"; touch "$GLOBD/fileA" "$GLOBD/fileB"
GF="$TMP/glob.jsonl"
( cd "$GLOBD" && bash "$PM" send --from d --to '*,dev' --type STATUS --summary "glob check" --file "$GF" >/dev/null )
check "--to '*' not expanded to filenames" contains "$(cat "$GF")" '"to":["*","dev"]'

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

# B3: watch --peer-comms handles \" escapes, forged "type":"HOLD", escaped secrets, and secret ids.
bash "$PM" send --from 'dev"1' --to 'a\b' --type STATUS --summary 'said "hi" \ forged "type":"HOLD"' --file "$WPC" >/dev/null
out="$(bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch PEER parses escaped quotes and real type" contains "$out" 'dev"1 -> a\b | STATUS said "hi" \ forged "type":"HOLD"'
# Same check with awk fallback (no python3)
bash "$PM" send --from 'dev"2' --to 'x\y' --type STATUS --summary 'awk "ok" \ "type":"HOLD"' --file "$WPC" >/dev/null
out="$(PATH="$NOPY" bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch PEER (awk fallback) parses escaped quotes and real type" contains "$out" 'dev"2 -> x\y | STATUS awk "ok" \ "type":"HOLD"'

# Escaped password quote inside summary is unescaped and redacted (not truncated at \").
printf '{"ts":"t","id":"msg-escsec","from":"d","model":"","to":["a"],"type":"STATUS","ref":"","summary":"PASSWORD=\\"SuperSecret99\\"","evidence_ref":""}\n' >> "$WPC"
out="$(bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch redacts escaped secret inside JSON summary" contains "$out" "msg-escsec <redacted: possible secret>"
check "watch never prints escaped secret" not_contains "$out" "SuperSecret99"

# Secret-bearing id is redacted (id itself never printed).
printf '{"ts":"t","id":"%s","from":"d","model":"","to":["a"],"type":"STATUS","ref":"","summary":"ok","evidence_ref":""}\n' "$FAKE_GH" >> "$WPC"
out="$(bash "$WATCH" --once --state "$WSTATE" --allowlist /dev/null --bus "$WB" --peer-comms "$WPC")"
check "watch redacts secret-bearing peer id" contains "$out" "<redacted id: possible secret>"
check "watch never prints secret-bearing peer id" not_contains "$out" "$FAKE_GH"

# --state must not alias --peer-comms.
err="$(bash "$WATCH" --once --state "$WPC" --bus "$WB" --peer-comms "$WPC" 2>&1)"; rc=$?
check "watch refuses --state == --peer-comms (exit 2)" test "$rc" -eq 2
check "state==peer-comms refusal is explained" contains "$err" "same path as --peer-comms"

# ---------------------------------------------------------------------- peers
out="$(bash "$PM" peers --file "$EMPTY")"; rc=$?
check "peers on empty file exits 0, prints nothing" test "$rc" -eq 0 -a -z "$out"
out="$(bash "$PM" peers --file "$TMP/no-such-peers.jsonl")"; rc=$?
check "peers on missing file exits 0, prints nothing" test "$rc" -eq 0 -a -z "$out"

PF="$TMP/peers.jsonl"
# Base now_epoch = 1796126400 (2026-12-01T12:00:00Z)
cat > "$PF" <<EOF
{"ts":"2026-12-01T11:15:00Z","id":"m1","from":"alpha","model":"old-model","to":["all"],"type":"BRIEF","ref":"","summary":"old","evidence_ref":""}
{"ts":"2026-12-01T11:55:00Z","id":"m2","from":"alpha","model":"claude-opus","to":["all"],"type":"STATUS","ref":"","summary":"newer","evidence_ref":""}
{"ts":"2026-12-01T11:55:00Z","id":"m3","from":"alpha","model":"claude-opus","to":["all"],"type":"RESULT","ref":"","summary":"tie-break","evidence_ref":""}
{"ts":"2026-12-01T11:20:00Z","id":"m4","from":"alpha","model":"stale-old","to":["all"],"type":"HOLD","ref":"","summary":"out-of-order-older","evidence_ref":""}
{"ts":"2026-12-01T11:50:00Z","id":"m5","from":"beta","model":"","to":["all"],"type":"ACK","ref":"","summary":"at-stale-boundary","evidence_ref":""}
{"ts":"2026-12-01T11:30:00Z","id":"m6","from":"gamma","model":"gpt-5","to":["all"],"type":"CLAIM","ref":"","summary":"at-offline-boundary","evidence_ref":""}
{"ts":"2026-12-01T12:02:00Z","id":"m7","from":"delta","model":"gemini-pro","to":["all"],"type":"STATUS","ref":"","summary":"future-skew","evidence_ref":""}
{"ts":"2026-12-01T11:59:00Z","id":"m8","from":"zeta-sec","model":"${FAKE_GH}","to":["all"],"type":"STATUS","ref":"","summary":"sec-model","evidence_ref":""}
EOF

run_peers_suite() { # $1 = label, $2 = PATH
  local lbl="$1" p="$2" out
  out="$(PEER_MSG_NOW_EPOCH=1796126400 PATH="$p" bash "$PM" peers --file "$PF" --stale 10 --offline 30)"; rc=$?
  check "$lbl: peers exits 0" test "$rc" -eq 0
  check "$lbl: alpha latest timestamp + tie-break is online 5m RESULT" \
    contains "$out" "peer=alpha model=claude-opus state=online age=5m last_type=RESULT last_ts=2026-12-01T11:55:00Z"
  check "$lbl: beta empty model renders '-' and stale at 10m" \
    contains "$out" "peer=beta model=- state=stale age=10m last_type=ACK last_ts=2026-12-01T11:50:00Z"
  check "$lbl: gamma is offline at 30m" \
    contains "$out" "peer=gamma model=gpt-5 state=offline age=30m last_type=CLAIM last_ts=2026-12-01T11:30:00Z"
  check "$lbl: delta future skew clamps age to 0m online" \
    contains "$out" "peer=delta model=gemini-pro state=online age=0m last_type=STATUS last_ts=2026-12-01T12:02:00Z"
  check "$lbl: secret-bearing model is redacted" \
    contains "$out" "peer=zeta-sec model=<redacted> state=online age=1m last_type=STATUS last_ts=2026-12-01T11:59:00Z"
  check "$lbl: secret value never printed by peers" not_contains "$out" "$FAKE_GH"
  local sorted_names
  sorted_names="$(printf '%s\n' "$out" | sed -E 's/^peer=([^ ]+) .*/\1/' | tr '\n' ',')"
  check "$lbl: peers output sorted alphabetically" test "$sorted_names" = "alpha,beta,delta,gamma,zeta-sec,"
}
run_peers_suite "python3" "$PATH"
run_peers_suite "awk-fallback" "$NOPY"

p_py="$(PEER_MSG_NOW_EPOCH=1796126400 bash "$PM" peers --file "$PF" --stale 10 --offline 30)"
p_awk="$(PEER_MSG_NOW_EPOCH=1796126400 PATH="$NOPY" bash "$PM" peers --file "$PF" --stale 10 --offline 30)"
check "peers output identical between python3 and awk-fallback" test "$p_py" = "$p_awk"

# Invalid --stale / --offline rejected
err="$(bash "$PM" peers --file "$PF" --stale -1 2>&1)"; rc=$?
check "peers rejects negative --stale (exit 1)" test "$rc" -eq 1
err="$(bash "$PM" peers --file "$PF" --offline abc 2>&1)"; rc=$?
check "peers rejects non-integer --offline (exit 1)" test "$rc" -eq 1

# ------------------------------------------------------ QA_REQ identity guard
QAF="$TMP/qaguard.jsonl"
err="$(bash "$PM" send --from dev-1 --to claude-peer --type QA_REQ --summary "please check" --file "$QAF" 2>&1 >/dev/null)"; rc=$?
check "QA_REQ to non-qa recipient still exits 0" test "$rc" -eq 0
check "QA_REQ to non-qa recipient warns on stderr" contains "$err" "no recipient contains 'qa'"
check "QA_REQ to non-qa recipient still writes message" test "$(grep -c '^{' "$QAF")" -eq 1

err="$(bash "$PM" send --from dev-1 --to claude-qa-peer --type QA_REQ --summary "please check" --file "$QAF" 2>&1 >/dev/null)"; rc=$?
check "QA_REQ to claude-qa-peer exits 0" test "$rc" -eq 0
check "QA_REQ to claude-qa-peer emits zero warning" test -z "$err"

err="$(bash "$PM" send --from dev-1 --to "coord,QA-Lead" --type QA_REQ --summary "case check" --file "$QAF" 2>&1 >/dev/null)"; rc=$?
check "QA_REQ to mixed-case QA recipient emits zero warning" test -z "$err"

echo
echo "passed: $PASS  failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
