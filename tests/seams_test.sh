#!/usr/bin/env bash
# seams_test.sh — BD_FAKE_SEAMS: faults and a fake clock for the code under test's bd calls.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/testlib.sh"
need python3 jq

T=$(mktemp -d "${TMPDIR:-/tmp}/bd-fake-seams-XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
fake_root "$T/r"
R="$T/r"
B() { bd -C "$R" "$@"; }
S() { local seams="$1"; shift; BD_FAKE_SEAMS="$seams" bd -C "$R" "$@"; } # one call under seams
# The same, for a call run with `&`: exec makes $! the call itself. Without it bash 3.2
# (macOS's /bin/bash) leaves $! a subshell, so a kill of it leaves the call hanging.
# timeout SECS CMD…: GNU timeout is not on macOS runners; perl's alarm is, and exec keeps the pid.
tmo() { local s="$1"; shift; perl -e 'alarm shift; exec @ARGV or exit 127' "$s" "$@"; }
SX() { local seams="$1"; shift; BD_FAKE_SEAMS="$seams" exec bd -C "$R" "$@"; }
now() { python3 -c 'import time; print(time.time())'; }
secs() { python3 -c 'import sys; print("%.1f" % (float(sys.argv[2]) - float(sys.argv[1])))' "$1" "$2"; }

echo "== with no BD_FAKE_SEAMS nothing changes"
is "list answers" "[]" "$(B list --json | jq -c .)"

echo "== fail"
ERR=$(S 'list => fail 7 boom: the store is locked' list --json 2>&1 >/dev/null); RC=$?
is "exits the given rc" "7" "$RC"
is "with the given stderr" "boom: the store is locked" "$ERR"
OUT=$(S 'list => fail 7 x' list --json 2>/dev/null)
is "prints nothing on stdout" "" "$OUT"
S 'list => fail 7 x' show nope --json >/dev/null 2>&1
is "another verb is untouched (show of a missing id is bd's own 1)" "1" "$?"
S 'list --limit 1 => fail 9' list --json >/dev/null 2>&1
is "an argument pattern that does not match leaves the call alone" "0" "$?"
S 'list *--limit 1 => fail 9' list --json --limit 1 >/dev/null 2>&1
is "and one that does match fails it" "9" "$?"
S 'gate create => fail 5' gate create --type=gh:pr --blocks x --json >/dev/null 2>&1
is "a verb with a subverb matches by both words" "5" "$?"
S '* => fail 3' list --json >/dev/null 2>&1
is "* matches every verb" "3" "$?"

echo "== on <range> (fail-once)"
rm -f "$R/.bd-fake.seams.json"
A=$(for i in 1 2 3; do S 'list => on 1 fail 4 first' list --json >/dev/null 2>&1; printf '%s' "$?"; done)
is "on 1 fails the first call only" "400" "$A"
rm -f "$R/.bd-fake.seams.json"
A=$(for i in 1 2 3 4; do S 'list => on 2-3 fail 4' list --json >/dev/null 2>&1; printf '%s' "$?"; done)
is "on 2-3 fails the second and third" "0440" "$A"
rm -f "$R/.bd-fake.seams.json"
A=$(for i in 1 2 3; do S 'list => on 2- fail 4' list --json >/dev/null 2>&1; printf '%s' "$?"; done)
is "on 2- fails from the second on" "044" "$A"
rm -f "$R/.bd-fake.seams.json"
A=$(for i in 1 2 3; do S 'list => on -2 fail 4' list --json >/dev/null 2>&1; printf '%s' "$?"; done)
is "on -2 fails the first two" "440" "$A"
rm -f "$R/.bd-fake.seams.json"
S 'list => on 1 fail 4' show nope --json >/dev/null 2>&1
S 'list => on 1 fail 4' list --json >/dev/null 2>&1
is "calls that do not match the matcher are not counted" "4" "$?"

echo "== reply (ordered canned answers)"
rm -f "$R/.bd-fake.seams.json"
SEQ='list --json => on 1 reply [{"id":"a-1"}]
list --json => on 2 reply []
list --json => on 3- reply [{"id":"a-9"}]'
A=$(for i in 1 2 3 4; do S "$SEQ" list --json | jq -c 'map(.id)'; done | tr '\n' ' ')
is "a sequence is one rule per call number, the last one repeating" '["a-1"] [] ["a-9"] ["a-9"] ' "$A"
is "reply keeps the text exactly, JSON braces and all" '{"count": 3}' "$(S 'list => reply {"count": 3}' list --json)"
S 'list => reply []' list --bogus >/dev/null 2>&1
is "a reply does not hide a flag bd-fake refuses (64)" "64" "$?"
: > "$BD_FAKE_REFUSAL_LOG"   # that refusal was the point

echo "== sleep"
t0=$(now); S 'list => sleep 0.7' list --json >/dev/null; t1=$(now)
python3 -c 'import sys; sys.exit(not 0.6 <= float(sys.argv[2]) - float(sys.argv[1]) < 3)' "$t0" "$t1"
check "sleep 0.7 takes about that long, then answers" $? "took $(secs "$t0" "$t1")s"
is "and the answer is the real one" "[]" "$(S 'list => sleep 0.1' list --json | jq -c .)"
SX 'list => sleep forever' list --json >/dev/null 2>&1 & P=$!
sleep 0.8
kill -0 "$P" 2>/dev/null; check "sleep forever is still running after a while" $?
kill "$P" 2>/dev/null; wait "$P" 2>/dev/null
rm -f "$R/.bd-fake.seams.json"
SX 'list => on 1 sleep forever' list --json >/dev/null 2>&1 & P=$!
sleep 0.5; kill "$P" 2>/dev/null; wait "$P" 2>/dev/null
is "the call that hung counted, so the next one is free" "[]" "$(S 'list => on 1 sleep forever' list --json | jq -c .)"
S 'list => sleep 0.2
list => fail 6 after the nap' list --json >/dev/null 2>&1
is "a sleep and a fail on one call: both apply" "6" "$?"

echo "== clock"
printf '100\n' > "$T/clock"
S '* => clock '"$T"'/clock 5' list --json >/dev/null
is "each matching call adds its step to the file" "105" "$(cat "$T/clock")"
S '* => clock '"$T"'/clock 5' info >/dev/null
S 'list => clock '"$T"'/clock 2.5' list --json >/dev/null
is "steps may be fractional, and a matcher limits the calls" "112.5" "$(cat "$T/clock")"
rm -f "$T/clock2"
S '* => clock '"$T"'/clock2 1' list --json >/dev/null
is "a file that is not there starts at 0" "1" "$(cat "$T/clock2")"
S '* => clock '"$T"'/clock2 -1' list --json >/dev/null
is "a negative step steps back" "0" "$(cat "$T/clock2")"
printf '0\n' > "$T/clock3"
for i in 1 2 3 4 5 6; do S '* => clock '"$T"'/clock3 1' list --json >/dev/null & done; wait
is "parallel calls each advance it once" "6" "$(cat "$T/clock3")"
printf '0\n' > "$T/clock4"
S '* => clock '"$T"'/clock4 5
* => fail 2' list --json >/dev/null 2>&1
is "a failed call advanced the clock too" "5" "$(cat "$T/clock4")"
printf '0\n' > "$T/clock5"
S 'list --bogus => clock '"$T"'/clock5 5' list --bogus >/dev/null 2>&1
is "a call bd-fake refuses does not" "0" "$(cat "$T/clock5")"
: > "$BD_FAKE_REFUSAL_LOG"

echo "== run (the test's own answer for a verb bd-fake does not have)"
cat > "$T/gc.sh" <<'EOF'
#!/bin/sh
echo "gc ran: $* in $BD_FAKE_ROOT" >&2
echo "out:$#"
exit 3
EOF
chmod +x "$T/gc.sh"
OUT=$(S "gc --skip-decay --force => run $T/gc.sh" gc --skip-decay --force 2>"$T/gc.err"); RC=$?
is "a matched call runs the command: its stdout" "out:2" "$OUT"
is "its exit code" "3" "$RC"
is "its argv, and the root in BD_FAKE_ROOT" "gc ran: --skip-decay --force in $(cd "$R" && pwd -P)" "$(cat "$T/gc.err")"
BD_FAKE_REFUSAL_LOG="$T/gc.log" S "gc --skip-decay --force => run $T/gc.sh" gc --other >/dev/null 2>&1
is "a flag the pattern does not name is still refused (64)" "64" "$?"
BD_FAKE_REFUSAL_LOG="$T/gc2.log" bd -C "$R" gc >/dev/null 2>&1
is "and with no seam, gc is refused as before" "64" "$?"
OUT=$(S "list => run echo hi" list --json)
is "run on a known verb replaces it, the call's args appended" "hi --json" "$OUT"

echo "== run never answers a call bd-fake refuses on a verb it knows"
RL="$T/run-refusals.log"
for case in 'show => run echo ran|show nope --limit 1' 'list => run echo ran|list --limt 5' \
            '* => run echo ran|frobnicate --x' 'gate => run echo ran|gate' \
            "gc --skip-decay --force => run echo ran|gc --skip-decay --force --bogus" \
            'gc * => run echo ran|gc --x' 'gate create => run echo ran|gate create --bogus'; do
  rule=${case%%|*}; call=${case#*|}
  read -ra callv <<<"$call"
  OUT=$(BD_FAKE_REFUSAL_LOG="$RL" S "$rule" "${callv[@]}" 2>/dev/null)
  rc=$?
  is "'$rule' on '$call' exits 64" "64" "$rc"
  is "and prints nothing" "" "$OUT"
done
: > "$BD_FAKE_REFUSAL_LOG"

echo "== no seam answers a call a verb body refuses (64, logged)"
B create --silent --title vis >/dev/null
VID=$(B list --json | jq -r '.[0].id')
RL2="$T/inverb.log"; : > "$RL2"
for case in "show => reply {}|show $VID" "show => run echo ran|show $VID" "list => run echo hi|list foo --json" \
            "* => fail 3|ready" "* => fail 3|list" "delete => reply ok|delete $VID x-2 --json" \
            "delete => reply ok|delete $VID --json" "gate list => reply []|gate list" \
            "ready => reply []|ready foo --json" "gate create => reply x|gate create foo --type gh:pr --blocks $VID" \
            "audit record => reply x|audit record foo" "create => reply x|create t --deps blocks:$VID"; do
  rule=${case%%|*}; call=${case#*|}
  read -ra callv <<<"$call"
  OUT=$(BD_FAKE_REFUSAL_LOG="$RL2" S "$rule" "${callv[@]}" 2>/dev/null); rc=$?
  is "'$rule' on '$call' exits 64" "64" "$rc"
  is "and prints nothing" "" "$OUT"
done
is "each was logged as a refusal" "12" "$(wc -l < "$RL2" | tr -d ' ')"
is "a fault on a call that is not refused still fires" "3" "$(S '* => fail 3' ready --json >/dev/null 2>&1; echo $?)"
B show nope >/dev/null 2>&1
is "show of a missing id without --json is still bd's own 1" "1" "$?"

echo "== a sleep too large for time.sleep is 64 at parse time"
for v in 1e300 1000000001 1e10; do
  BD_FAKE_REFUSAL_LOG="$T/bad.log" tmo 5 env BD_FAKE_SEAMS="list => sleep $v" bd -C "$R" list --json >/dev/null 2>&1
  is "sleep $v exits 64" "64" "$?"
done
S 'list => sleep 0.01' list --json >/dev/null 2>&1
is "a small sleep still runs" "0" "$?"

echo "== a rule that can never fire is 64 at parse time"
for bad in 'gate creat => fail 3' 'show --limit => fail 3' 'list --limt => fail 3' 'gate --json => fail 3' \
           'dep nope => fail 3' 'gc* => run echo gc' 'gc * => run echo gc' 'gate create --bogus => fail 3' \
           'gc* => fail 3' 'comments add --bogus => reply x'; do
  BD_FAKE_REFUSAL_LOG="$T/bad.log" S "$bad" list --json >/dev/null 2>&1
  is "'$bad' exits 64" "64" "$?"
done
for ok in 'show --json => reply {}' 'list *--limit 1 => fail 3' 'list --limit=1 => fail 3' 'gate create --type gh:pr => fail 3' \
          'gate cre* => fail 3' 'comments add => fail 3' 'comments x-1 --json => fail 3' 'gc --force => run echo gc' 'g* => fail 3'; do
  : > "$T/bad.log"
  BD_FAKE_REFUSAL_LOG="$T/bad.log" S "$ok" list --json >/dev/null 2>&1
  is "'$ok' is accepted" "" "$(cat "$T/bad.log")"
done
is "show --json fires on show --json x" "0" "$(S 'show --json => reply {}' show --json "$VID" >/dev/null 2>&1; echo $?)"

echo "== a bad rule value is 64, never a traceback (exit 1 is bd's own refusal)"
for bad in 'list => sleep -1' 'list => sleep inf' 'list => sleep nan' 'list => clock /tmp/x inf' \
           'list => clock /tmp/x nan' 'lsit => fail 3' 'foo bar => sleep 1'; do
  ERR=$(BD_FAKE_REFUSAL_LOG="$T/bad2.log" S "$bad" list --json 2>&1 >/dev/null); rc=$?
  is "'$bad' exits 64" "64" "$rc"
  case "$ERR" in *Traceback*) fail "'$bad' printed a traceback" "$ERR";; esac
done
BD_FAKE_REFUSAL_LOG="$T/bad2.log" S "list => clock $T/no-such-dir/c 1" list --json >/dev/null 2>&1
is "a clock file in a directory that is not there is 64" "64" "$?"
printf 'not json{' > "$R/.bd-fake.seams.json"
BD_FAKE_REFUSAL_LOG="$T/bad2.log" S 'list => on 1 fail 4' list --json >/dev/null 2>&1
is "a corrupt counts file is 64" "64" "$?"
printf '[1]' > "$R/.bd-fake.seams.json"
BD_FAKE_REFUSAL_LOG="$T/bad2.log" S 'list => on 1 fail 4' list --json >/dev/null 2>&1
is "and so is a counts file that is not an object" "64" "$?"
rm -f "$R/.bd-fake.seams.json"
printf 'inf\n' > "$T/clockinf"
BD_FAKE_REFUSAL_LOG="$T/bad2.log" S "list => clock $T/clockinf 1" list --json >/dev/null 2>&1
is "a clock file holding inf is 64" "64" "$?"
: > "$BD_FAKE_REFUSAL_LOG"
S '* => fail 3' list --json >/dev/null 2>&1
is "a * first word is still fine" "3" "$?"
S 'li* => fail 3' list --json >/dev/null 2>&1
is "and so is a pattern in the first word" "3" "$?"
S 'gate create *--type=gh:pr* => fail 5' gate create --type=gh:pr --blocks x --json >/dev/null 2>&1
is "a subverb matcher is a known first word" "5" "$?"

echo "== one clock file shared by two roots stays exact"
fake_root "$T/r2"
printf '0\n' > "$T/clockshared"
for i in $(seq 1 20); do
  BD_FAKE_SEAMS="* => clock $T/clockshared 1" bd -C "$R" list --json >/dev/null &
  BD_FAKE_SEAMS="* => clock $T/clockshared 1" bd -C "$T/r2" list --json >/dev/null &
done; wait
is "40 parallel calls across two roots add 40" "40" "$(cat "$T/clockshared")"

echo "== a bad BD_FAKE_SEAMS is refused, not ignored"
for bad in 'list' 'list => frobnicate' 'list => fail' 'list => fail x' 'list => fail 0' 'list => on x fail 1' \
           'list => sleep soon' 'list => clock /tmp/x' 'list => clock /tmp/x many' 'list => run'; do
  BD_FAKE_REFUSAL_LOG="$T/bad.log" S "$bad" list --json >/dev/null 2>&1
  is "'$bad' exits 64" "64" "$?"
done
: > "$BD_FAKE_REFUSAL_LOG"
BD_FAKE_SEAMS=$'# a comment\n\nlist => fail 3\n' bd -C "$R" list --json >/dev/null 2>&1
is "comments and blank lines are skipped" "3" "$?"

echo "== BD_FAKE_LOG still logs a faulted call"
BD_FAKE_LOG="$T/log" S 'list => fail 7' list --json >/dev/null 2>&1
is "with the rc the caller saw" "7" "$(jq -r .exit "$T/log")"

echo "== list --type"
B create --silent --type epic --title e1 >/dev/null
B create --silent --type task --title t1 >/dev/null
is "filters on issue_type" '["e1"]' "$(B list --json --type epic | jq -c 'map(.title)')"
is "and combines with --all" '["e1"]' "$(B list --all --json --type epic | jq -c 'map(.title)')"

echo "== a rule that can fire is never refused as dead; a dead one still is"
B create --silent --title fl >/dev/null
FID=$(B list --json | jq -r '.[0].id')
FL="$T/flags.log"; : > "$FL"
BD_FAKE_REFUSAL_LOG="$FL" S "note $FID use --force => fail 3" note "$FID" 'use --force' >/dev/null 2>&1
is "a --word inside a positional with a space fires" "3" "$?"
BD_FAKE_REFUSAL_LOG="$FL" S 'create --title --weird => fail 3' create --title --weird --silent >/dev/null 2>&1
is "the value of a string flag is not a flag" "3" "$?"
BD_FAKE_REFUSAL_LOG="$FL" S 'close --reason --odd => fail 3' close --reason --odd "$FID" >/dev/null 2>&1
is "nor another verb's string flag value" "3" "$?"
BD_FAKE_REFUSAL_LOG="$FL" S 'list --limit 5 --json => fail 3' list --limit 5 --json >/dev/null 2>&1
is "a real flag with a value is still checked past" "3" "$?"
is "none of those was logged as a refusal" "0" "$(wc -l < "$FL" | tr -d ' ')"
for rule in 'show --limit => fail 3' 'list --limt 5 => fail 3' 'list --json --limt 5 => fail 3' 'create --title t --limt => fail 3'; do
  BD_FAKE_REFUSAL_LOG="$FL" S "$rule" list --json >/dev/null 2>&1
  is "'$rule' is still refused (64)" "64" "$?"
done
is "and each was logged" "4" "$(wc -l < "$FL" | tr -d ' ')"

echo "== 97 is part of the promise: no seam answers a no-store or init-over-real-store call"
mkdir -p "$T/empty" "$T/realstore/.beads"
printf '{"database":"dolt"}' > "$T/realstore/.beads/metadata.json"
RL3="$T/r97.log"; : > "$RL3"
for case in "list => reply []|$T/empty|list --json" "show => reply {}|$T/empty|show x-1 --json" \
            "* => fail 3|$T/empty|ready --json" "info => reply {}|$T/empty|info --json" \
            "init => reply ok|$T/realstore|init --quiet" "* => fail 3|$T/realstore|init --quiet" \
            "list => sleep forever|$T/empty|list --json"; do
  IFS='|' read -r rule dir call <<<"$case"; read -ra callv <<<"$call"
  OUT=$(BD_FAKE_REFUSAL_LOG="$RL3" BD_FAKE_SEAMS="$rule" tmo 5 bd -C "$dir" "${callv[@]}" 2>/dev/null); rc=$?
  is "'$rule' on '$call' exits 97" "97" "$rc"
  is "and prints nothing" "" "$OUT"
done
is "each was logged as a refusal" "7" "$(wc -l < "$RL3" | tr -d ' ')"
: > "$BD_FAKE_REFUSAL_LOG"
is "a seam still answers a call on a root with a store" "3" "$(S 'list => fail 3' list --json >/dev/null 2>&1; echo $?)"
is "and one bd would answer 1 for stays a seam's" "3" "$(BD_FAKE_SEAMS='show => fail 3' bd -C "$T/empty" show --json >/dev/null 2>&1; echo $?)"

echo "== count and --readonly are matched like any verb"
B create --silent --title c1 --labels a >/dev/null
is "count => fail" "7" "$(S 'count => fail 7 boom' count --json >/dev/null 2>&1; echo $?)"
is "under --readonly too, which is no part of the call's text" "7" "$(S 'count => fail 7 boom' --readonly count --json >/dev/null 2>&1; echo $?)"
is "count => reply is its answer" '{"count":99}' "$(S 'count => reply {"count":99}' count --json)"
is "an argument pattern reaches count's flags" '{"x":1}' "$(S 'count *--by-status* => reply {"x":1}' count --label a --by-status --json)"
is "and misses a count without them" "1" "$(S 'count *--by-status* => reply {"x":1}' count --label a --json | jq .count)"
is "the caller's call: --readonly -C ROOT count --label L --by-status --json" '{"x":2}' \
  "$(S 'count --label a --by-status --json => reply {"x":2}' --readonly count --label a --by-status --json)"
is "list *--limit 1* fires on --readonly list --limit 1 --json" "9" "$(S 'list *--limit 1* => fail 9' --readonly list --limit 1 --json >/dev/null 2>&1; echo $?)"
is "a flag after the verb is stripped from the text as well" "9" "$(S 'list --json => fail 9' list --json --readonly >/dev/null 2>&1; echo $?)"
is "list *--limit 0 --all* fires on the other health call" "9" "$(S 'list *--limit 0 --all* => fail 9' --readonly list --limit 0 --all --json >/dev/null 2>&1; echo $?)"
OUT=$(SX 'count => sleep forever' count --json 2>&1 >/dev/null & p=$!; sleep 1; if kill -0 $p 2>/dev/null; then echo hung; kill $p; wait $p 2>/dev/null; else echo returned; fi)
is "count => sleep forever hangs for a timeout to kill" "hung" "$OUT"
SX 'count => on 1 sleep forever' count --json >/dev/null 2>&1 & P1=$!; sleep 1
is "on 1 hangs the first call" "alive" "$(kill -0 $P1 2>/dev/null && echo alive || echo gone)"; kill $P1 2>/dev/null; wait $P1 2>/dev/null
is "and the second is answered" "$(B count --json | jq -c .)" "$(S 'count => on 1 sleep forever' count --json | jq -c .)"
S "count => clock $T/clk 5" --readonly count --json >/dev/null; S "count => clock $T/clk 5" count --label a --json >/dev/null
is "count => clock moves the clock once a call" "10" "$(cat "$T/clk")"
BD_FAKE_REFUSAL_LOG="$T/cs.log" S 'count => reply x' count --assignee bob --json >/dev/null 2>&1
is "a seam does not answer a count flag bd-fake refuses" "64" "$?"
BD_FAKE_REFUSAL_LOG="$T/cs.log" S 'count => reply x' count >/dev/null 2>&1
is "nor count without --json" "64" "$?"
is "a rule on count's own flag is not dead, and misses a plain count" "0" "$(S 'count --by-status => fail 3' count --json >/dev/null 2>&1; echo $?)"
is "count --label --by-status => fail is live" "3" "$(S 'count --label a --by-status => fail 3' count --label a --by-status --json >/dev/null 2>&1; echo $?)"
BD_FAKE_REFUSAL_LOG="$T/cs.log" S 'count --assignee bob => fail 3' count --json >/dev/null 2>&1
is "a rule on a count flag bd-fake refuses is dead, 64" "64" "$?"
BD_FAKE_REFUSAL_LOG="$T/cs.log" S 'counts => fail 3' count --json >/dev/null 2>&1
is "and 'counts' is no verb" "64" "$?"
mkdir -p "$T/empty2"
BD_FAKE_REFUSAL_LOG="$T/cs.log" BD_FAKE_SEAMS='count => reply {}' bd --readonly -C "$T/empty2" count --json >/dev/null 2>&1
is "a seam does not answer a count on a root with no store, 97" "97" "$?"
BD_FAKE_REFUSAL_LOG="$T/cs.log" BD_FAKE_SEAMS='create => reply {}' bd --readonly -C "$T/empty2" create --silent --title x >/dev/null 2>&1
is "nor a --readonly write on one, 97 before bd's own refusal" "97" "$?"
is "a seam answers a --readonly write on a root with a store, as it does bd's other own errors" "3" \
  "$(S 'create => fail 3' --readonly create --silent --title x >/dev/null 2>&1; echo $?)"
is "and with no seam that write is refused" "1" "$(S 'list => fail 3' --readonly create --silent --title x >/dev/null 2>&1; echo $?)"
is "BD_READONLY=1 is the same: a seam answers the write" "3" \
  "$(BD_READONLY=1 S 'create => fail 3' create --silent --title x >/dev/null 2>&1; echo $?)"
is "and with no seam on it, it is refused" "1" "$(BD_READONLY=1 S 'list => fail 3' create --silent --title x >/dev/null 2>&1; echo $?)"
is "a seam on a read still fires under BD_READONLY=1" "3" "$(BD_READONLY=1 S 'list => fail 3' list --json >/dev/null 2>&1; echo $?)"
is "a reply seam answers a write under it" '{"x":1}' "$(BD_READONLY=1 S 'create => reply {"x":1}' create --silent --title x 2>/dev/null)"
BD_FAKE_REFUSAL_LOG="$T/cs.log" BD_READONLY=1 BD_FAKE_SEAMS='create => reply {}' bd -C "$T/empty2" create --silent --title x >/dev/null 2>&1
is "BD_READONLY=1 on a root with no store: 97 before any seam" "97" "$?"
cp "$R/.beads/config.yaml" "$T/cfg.orig"; printf 'readonly: true\n' >> "$R/.beads/config.yaml"
is "readonly: true in config.yaml is the same: a seam answers the write" "3" \
  "$(S 'create => fail 3' create --silent --title x >/dev/null 2>&1; echo $?)"
is "and a seam on a read fires" "3" "$(S 'list => fail 3' list --json >/dev/null 2>&1; echo $?)"
cp "$T/cfg.orig" "$R/.beads/config.yaml"
: > "$BD_FAKE_REFUSAL_LOG"

echo "== export and flatten are matched like any verb"
ERR=$(S 'flatten --force => fail 1 boom' flatten --force 2>&1 >/dev/null); RC=$?
is "flatten --force => fail 1 boom fails it" "1 boom" "$RC $ERR"
is "and the store's commit count is untouched" "$(B flatten --dry-run --json | jq .commit_count)" \
  "$(S 'flatten --force => fail 1 boom' flatten --force >/dev/null 2>&1; B flatten --dry-run --json | jq .commit_count)"
is "flatten --dry-run is not matched by it" "true" "$(S 'flatten --force => fail 1 boom' flatten --dry-run --json | jq .dry_run)"
is "flatten *--dry-run* => reply" '{"commit_count":80}' "$(S 'flatten *--dry-run* => reply {"commit_count":80}' flatten --dry-run --json)"
is "flatten -f matches by its own spelling" "3" "$(S 'flatten -f => fail 3' flatten -f >/dev/null 2>&1; echo $?)"
is "export -o => fail" "4" "$(S 'export -o * => fail 4' export -o "$T/x.jsonl" >/dev/null 2>&1; echo $?)"
[[ ! -e "$T/x.jsonl" ]]; check "and wrote no file" $?
is "export --output => reply" "hi" "$(S 'export --output * => reply hi' export --output "$T/x.jsonl" 2>/dev/null)"
OUT=$(SX 'flatten => sleep forever' flatten --force --json 2>&1 >/dev/null & p=$!; sleep 1; if kill -0 $p 2>/dev/null; then echo hung; kill $p; wait $p 2>/dev/null; else echo returned; fi)
is "flatten => sleep forever hangs for a timeout to kill" "hung" "$OUT"
S "export => clock $T/clk2 5" export >/dev/null; S "flatten => clock $T/clk2 5" flatten --dry-run >/dev/null
is "and clock moves" "10" "$(cat "$T/clk2")"
for rule in 'flatten --all => fail 3' 'export --all => fail 3' 'export --include-memories => fail 3' 'flaten => fail 3'; do
  BD_FAKE_REFUSAL_LOG="$T/ef.log" S "$rule" list --json >/dev/null 2>&1
  is "'$rule' can never fire: 64" "64" "$?"
done
BD_FAKE_REFUSAL_LOG="$T/ef.log" S 'export => reply x' export --all >/dev/null 2>&1
is "no seam answers an export flag bd-fake refuses" "64" "$?"
BD_FAKE_REFUSAL_LOG="$T/ef.log" S 'flatten => reply x' flatten x --force >/dev/null 2>&1
is "nor a flatten with a positional" "64" "$?"
mkdir -p "$T/empty3"
BD_FAKE_REFUSAL_LOG="$T/ef.log" BD_FAKE_SEAMS='flatten => reply {}' bd -C "$T/empty3" flatten --force >/dev/null 2>&1
is "nor a flatten on a root with no store, 97" "97" "$?"
BD_FAKE_REFUSAL_LOG="$T/ef.log" BD_FAKE_SEAMS='export => reply {}' bd -C "$R" export -o "$HOME/.bd-fake-never-$$.jsonl" >/dev/null 2>&1
is "nor an export -o outside the fence, 97" "97" "$?"
[[ ! -e "$HOME/.bd-fake-never-$$.jsonl" ]]; check "which wrote nothing" $?
is "a seam answers a --readonly flatten --force, bd's own refusal" "3" \
  "$(S 'flatten => fail 3' --readonly flatten --force >/dev/null 2>&1; echo $?)"

echo "== no seams, no re or json import cost"
if python3 -c 'import sys; sys.exit(sys.version_info < (3, 13))'; then
  OUT=$(python3 -X importtime -IS "$BD_FAKE" -C "$R" list --json 2>&1 >/dev/null | grep -E '\| +(re|json|fnmatch|shlex)$')
  is "a call without BD_FAKE_SEAMS imports none of them" "" "$OUT"
fi

report
