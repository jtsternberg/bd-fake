#!/usr/bin/env bash
# fake_test.sh — bd-fake on its own. The shapes asserted here are the ones
# contract_test.sh checks against a real bd.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/testlib.sh"
need python3 jq

T=$(mktemp -d "${TMPDIR:-/tmp}/bd-fake-test-XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
fake_root "$T/beads"
R="$T/beads"
B() { bd -C "$R" "$@"; }
has() { [[ "$3" == *"$2"* ]]; check "$1" $? "wanted '$2' in: $3"; }

echo "== init and info"
[[ -f "$R/.bd-fake.json" && -d "$R/.beads" ]]; check "init makes the store and a .beads dir" $?
# A real bd pointed at this root must fail closed rather than fall back to the
# caller's database: the metadata names a port nothing listens on.
is "metadata.json names a dead server" "server 1" \
  "$(jq -r '"\(.dolt_mode) \(.dolt_server_port)"' "$R/.beads/metadata.json")"
# The port file is what bd now reads first; metadata's port is deprecated there.
is "and so does the port file" "1" "$(cat "$R/.beads/dolt-server.port" 2>/dev/null)"
# An unreachable configured port is what makes bd try starting a server of its own.
grep -qx '  auto-start: false' "$R/.beads/config.yaml" 2>/dev/null
check "config.yaml turns bd's server auto-start off" $? "$(cat "$R/.beads/config.yaml" 2>/dev/null)"
(cd "$R" && bd init --non-interactive --init-if-missing --skip-agents --skip-hooks --prefix arun >/dev/null 2>&1)
is "a second init is a no-op" "0" "$?"
mkdir -p "$T/realroot/.beads"; echo '{"dolt_mode":"server","dolt_server_port":3308}' > "$T/realroot/.beads/metadata.json"
(cd "$T/realroot" && BD_FAKE_REFUSAL_LOG="$T/init.log" bd init --non-interactive --init-if-missing \
  --skip-agents --skip-hooks --prefix arun >/dev/null 2>&1)
is "init over a real bd's metadata.json is refused" "97" "$?"
is "and leaves it as it was" '{"dolt_mode":"server","dolt_server_port":3308}' "$(cat "$T/realroot/.beads/metadata.json")"
grep -q 'real bd store' "$T/init.log"; check "and is logged" $? "$(cat "$T/init.log" 2>/dev/null)"
OUT=$(B info); is "info exits 0" "0" "$?"
grep -q '^Database: ' <<<"$OUT"; check "and prints the Database line" $? "$OUT"
mkdir -p "$T/nostore"
BD_FAKE_REFUSAL_LOG="$T/guard.log" bd -C "$T/nostore" info >/dev/null 2>&1
is "a root with no store is refused" "97" "$?"
grep -q 'no beads store' "$T/guard.log"; check "and logged" $? "$(cat "$T/guard.log" 2>/dev/null)"
mkdir -p "$HOME/.bd-fake-never-$$" 2>/dev/null && {
  BD_FAKE_REFUSAL_LOG="$T/guard2.log" bd -C "$HOME/.bd-fake-never-$$" info >/dev/null 2>&1
  is "by default a dir outside the temp dirs is refused" "97" "$?"
  grep -q 'outside BD_FAKE_ALLOWED_ROOTS' "$T/guard2.log"; check "naming the setting" $? "$(cat "$T/guard2.log" 2>/dev/null)"
  rmdir "$HOME/.bd-fake-never-$$"; }

echo "== version flags work anywhere"
# A requirements check runs them from wherever it is, outside every temp dir.
OUT=$(cd / && bd --version 2>&1); is "--version outside the fence exits 0" "0" "$?"
is "and names bd's version" "bd version 1.3.0 (bd-fake)" "$OUT"
OUT=$(cd / && bd version 2>&1); is "so does the version verb" "0 bd version 1.3.0 (bd-fake)" "$? $OUT"
OUT=$(cd / && bd --bd-fake-version 2>&1); is "--bd-fake-version exits 0" "0" "$?"
is "and prints the package's own version" "bd-fake $(jq -r .version "$_TESTLIB_DIR/../package.json")" "$OUT"

echo "== BD_FAKE_ALLOWED_ROOTS"
mkdir -p "$T/allowed/r" "$T/other/r"
BD_FAKE_ALLOWED_ROOTS="$T/allowed" fake_root "$T/allowed/r"
BD_FAKE_ALLOWED_ROOTS="$T/allowed" bd -C "$T/allowed/r" info >/dev/null 2>&1
is "a root under one of its prefixes is allowed" "0" "$?"
BD_FAKE_ALLOWED_ROOTS="$T/allowed" BD_FAKE_REFUSAL_LOG="$T/ar.log" bd -C "$R" info >/dev/null 2>&1
is "and one outside every prefix is refused, the temp dir included" "97" "$?"
BD_FAKE_ALLOWED_ROOTS="$T/nope:$T/allowed" bd -C "$T/allowed/r" info >/dev/null 2>&1
is "the prefixes are colon-separated" "0" "$?"
BD_FAKE_ALLOWED_ROOTS="$T/allowed" BD_FAKE_REFUSAL_LOG="$T/ar.log" bd -C "$T/allowed" info >/dev/null 2>&1
is "the prefix itself is not a root under it" "97" "$?"
BD_FAKE_ALLOWED_ROOTS="$T/allow" BD_FAKE_REFUSAL_LOG="$T/ar.log" bd -C "$T/allowed/r" info >/dev/null 2>&1
is "a prefix matches whole path components only" "97" "$?"
ln -s "$HOME" "$T/home-link"
BD_FAKE_REFUSAL_LOG="$T/ar.log" bd -C "$T/home-link" info >/dev/null 2>&1
is "a symlink out of the fence is resolved before the check" "97" "$?"

if [[ "$(uname -s)" == Darwin ]]; then
  # What mktemp uses with no TMPDIR set: a clean shell's temp dir is still a temp dir.
  DT=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)bd-fake-dt-XXXXXX")
  (cd "$DT" && env -u TMPDIR bd init --quiet --prefix dt >/dev/null 2>&1)
  is "with TMPDIR unset, macOS's per-user temp dir is allowed by default" "0" "$?"
  rm -rf "$DT"
fi

echo "== BD_FAKE_LOG records every call"
BD_FAKE_LOG="$T/calls.log" B show --json "$R-none" >/dev/null 2>&1
(cd "$R" && BD_FAKE_LOG="$T/calls.log" bd list --json --label 'a b' >/dev/null)
is "one line per call" "2" "$(wc -l < "$T/calls.log" | tr -d ' ')"
is "with the argv as given and the cwd" "$(jq -nc --arg c "$PWD" --arg r "$R" '[[$c, ["-C",$r,"show","--json",($r+"-none")]]]')" \
  "$(head -1 "$T/calls.log" | jq -c '[[.cwd, .argv]]')"
is "argv words keep their spaces" '["list","--json","--label","a b"]' "$(sed -n 2p "$T/calls.log" | jq -c .argv)"
is "each line carries the call's exit code" "1 0" "$(jq -rs '[.[].exit] | join(" ")' "$T/calls.log")"
BD_FAKE_LOG="$T/c64.log" BD_FAKE_REFUSAL_LOG="$T/u0.log" B frobnicate >/dev/null 2>&1
is "an unsupported call is one line" "1" "$(wc -l < "$T/c64.log" | tr -d ' ')"
is "with its exit and why" "64 frobnicate unsupported: verb 'frobnicate'" \
  "$(jq -r '"\(.exit) \(.argv[2]) \(.error)"' "$T/c64.log")"
BD_FAKE_LOG="$T/c97.log" BD_FAKE_REFUSAL_LOG="$T/u0.log" bd -C "$T/nostore" info >/dev/null 2>&1
is "and so is a refused one" "1 97" "$(wc -l < "$T/c97.log" | tr -d ' ') $(jq -r .exit "$T/c97.log")"
BD_FAKE_LOG="$T/c0.log" B info >/dev/null
is "a call that ran logs exit 0 and no error" "1 0 null" \
  "$(wc -l < "$T/c0.log" | tr -d ' ') $(jq -r '"\(.exit) \(.error)"' "$T/c0.log")"

echo "== unknown verbs and flags fail loudly"
BD_FAKE_REFUSAL_LOG="$T/u.log" B frobnicate >/dev/null 2>"$T/err"; is "an unknown verb is exit 64" "64" "$?"
has "with the argv on stderr" "frobnicate" "$(cat "$T/err")"
BD_FAKE_REFUSAL_LOG="$T/u.log" B list --json --bogus >/dev/null 2>"$T/err"; is "an unknown flag is exit 64" "64" "$?"
has "naming it" "--bogus" "$(cat "$T/err")"
has "and both go to the refusal log, so a harness can fail a case that swallowed them" "--bogus" "$(grep frobnicate -A1 "$T/u.log" 2>/dev/null)"

echo "== create and show"
E=$(B create --silent --type epic --priority 1 --title "Epic one" \
  --labels "agentic-run,agentic-run:run,agentic-run:state:starting" --metadata '{"origin":"issue","n":"7"}')
[[ "$E" =~ ^arun-[0-9a-z]+$ ]]; check "--silent prints a <prefix>-<base36> id" $? "$E"
T1=$(B create --silent --type task --priority 1 --parent "$E" --no-inherit-labels --title build \
  --labels "agentic-run:phase,agentic-run:state:pending" --metadata '{"run_kind":"phase","phase_index":"1"}')
is "a child is <parent>.1" "$E.1" "$T1"
T2=$(B create --silent --type task --priority 1 --parent "$E" --no-inherit-labels --title sr \
  --labels "agentic-run:phase,agentic-run:state:pending" --metadata '{"run_kind":"phase","phase_index":"2"}' \
  --deps "$T1")
is "the next is <parent>.2" "$E.2" "$T2"
T3=$(B create --silent --type task --priority 1 --parent "$E" --title inherits)
is "without --no-inherit-labels a child takes the parent's labels" \
  '["agentic-run","agentic-run:run","agentic-run:state:starting"]' "$(B show "$T3" --json | jq -c '.[0].labels')"
J=$(B show "$E" --json)
is "show is an array of one" "1" "$(jq length <<<"$J")"
is "with the issue's fields" "Epic one|open|1|epic|7" \
  "$(jq -r '.[0] | "\(.title)|\(.status)|\(.priority)|\(.issue_type)|\(.metadata.n)"' <<<"$J")"
is "labels sorted" '["agentic-run","agentic-run:run","agentic-run:state:starting"]' "$(jq -c '.[0].labels' <<<"$J")"
is "an epic with no dependencies has no dependencies key" "false" "$(jq '.[0] | has("dependencies")' <<<"$J")"
is "show counts every dependent, children included" "3" "$(jq '.[0].dependent_count' <<<"$J")"
J=$(B show "$T2" --json)
is "show carries each dependency as the full issue" "$T1 blocks build|$E parent-child Epic one" \
  "$(jq -r '[.[0].dependencies[] | "\(.id) \(.dependency_type) \(.title)"] | join("|")' <<<"$J")"
is "and the parent" "$E" "$(jq -r '.[0].parent' <<<"$J")"
is "and the timestamps" "true" \
  "$(jq '.[0] | (.created_at|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")) and (.updated_at != null)' <<<"$J")"
is "several ids in one show" "$T1 $T2" "$(B show "$T1" "$T2" --json | jq -r '[.[].id]|join(" ")')"
OUT=$(B show "$T1" arun-nope --json 2>"$T/err"); is "show with one id missing exits 0" "0" "$?"
is "with the ids it found" "$T1" "$(jq -r '[.[].id]|join(" ")' <<<"$OUT")"
has "and names the missing one on stderr" "Issue arun-nope not found" "$(cat "$T/err")"
OUT=$(B show arun-nope --json 2>/dev/null); is "a missing id is exit 1" "1" "$?"
jq -e '.[0]' <<<"$OUT" >/dev/null 2>&1; is "and its stdout is no issue" "5" "$?"

echo "== list"
J=$(B list --json --label agentic-run:phase --parent "$E" --all)
is "list --parent is that parent's children, by label" "$T1 $T2" "$(jq -r '[.[].id]|sort|join(" ")' <<<"$J")"
is "list carries dependencies as link rows" "$T1 blocks|$E parent-child" \
  "$(jq -r '.[] | select(.id=="'"$T2"'") | [.dependencies[] | "\(.depends_on_id) \(.type)"] | join("|")' <<<"$J")"
is "and its counts leave parent-child out" "1 0" \
  "$(jq -r '.[] | select(.id=="'"$T2"'") | "\(.dependency_count) \(.dependent_count)"' <<<"$J")"
is "--label is AND" "$E" "$(B list --json --label agentic-run:run --label agentic-run:state:starting --limit 0 \
  | jq -r '[.[].id | select(. == "'"$E"'")] | join(" ")')"
is "a comma in --label is AND too" "2" "$(B list --json --label 'agentic-run:run,agentic-run' | jq length)"
is "--metadata-field matches the stored value" "$E" \
  "$(B list --json --label agentic-run:run --limit 0 --metadata-field origin=issue --metadata-field n=7 | jq -r '.[].id')"
is "and a mismatch matches nothing" "0" \
  "$(B list --json --label agentic-run:run --metadata-field origin=pr | jq length)"
is "--limit caps the list" "2" "$(B list --json --limit 2 | jq length)"
for i in $(seq 1 55); do B create --silent --title "bulk$i" --labels bulk >/dev/null; done
is "captured, list has no 50-row default" "55" "$(B list --json --label bulk | jq length)"

echo "== update"
B update "$T1" --set-metadata a=1 --set-metadata 'b=x=y' --set-metadata 'c=007' --set-metadata 'd=true' \
  --set-metadata 'e={"k":1}' --set-metadata 'f=' --set-metadata 'g=1e3' --append-notes "note one" >/dev/null
is "update exits 0" "0" "$?"
B update "$T1" --append-notes "note two" --unset-metadata a --unset-metadata never >/dev/null
J=$(B show "$T1" --json | jq -c '.[0]')
# bd stores a value that parses as a JSON number, boolean or null as that, and
# everything else as the string it was given.
is "set-metadata stores JSON scalars as JSON, the rest as strings" \
  '{"b":"x=y","c":"007","d":true,"e":"{\"k\":1}","f":"","g":1000,"phase_index":"1","run_kind":"phase"}' \
  "$(jq -c '.metadata' <<<"$J")"
is "append-notes joins with a newline" "note one
note two" "$(jq -r '.notes' <<<"$J")"
B update "$T1" --remove-label agentic-run:state:pending --add-label agentic-run:state:blocked --status blocked >/dev/null
is "labels move and status sets" '["agentic-run:phase","agentic-run:state:blocked"] blocked' \
  "$(B show "$T1" --json | jq -c '.[0] | [.labels, .status]' | jq -r '"\(.[0]|tojson) \(.[1])"')"
B update "$T1" --set-labels 'x,y' --set-labels z >/dev/null
is "set-labels replaces them all" '["x","y","z"]' "$(B show "$T1" --json | jq -c '.[0].labels')"
B update "$T1" --set-metadata noeq >/dev/null 2>&1; is "a set-metadata with no = is exit 1" "1" "$?"
B update arun-nope --set-metadata a=b >/dev/null 2>&1; is "a missing id is exit 1" "1" "$?"
B update "$T2" --status closed >/dev/null 2>"$T/err"; is "closing an issue with an open blocker is refused" "1" "$?"
has "naming the blocker" "$T1" "$(cat "$T/err")"
B update "$E" --status closed >/dev/null 2>"$T/err"; is "closing a parent with open children is refused" "1" "$?"
has "saying why" "open child" "$(cat "$T/err")"
B update "$T1" --status closed >/dev/null; is "an unblocked issue closes" "0" "$?"
J=$(B show "$T1" --json | jq -c '.[0]')
is "with a closed_at" "closed true" "$(jq -r '"\(.status) \(.closed_at != null)"' <<<"$J")"
is "and list leaves it out without --all" "" \
  "$(B list --json --parent "$E" | jq -r '.[] | select(.id=="'"$T1"'") | .id')"
B update "$T1" --status open >/dev/null
is "reopening clears closed_at" "open false" "$(B show "$T1" --json | jq -r '.[0] | "\(.status) \(has("closed_at"))"')"
B update "$E" --status closed --force >/dev/null; is "--force closes a parent anyway" "0" "$?"
B update "$E" --status open >/dev/null

echo "== ready, dep, note, comments, close, delete"
E2=$(B create --silent --type epic --priority 1 --title E2 --labels agentic-run:run)
mkp() { B create --silent --type task --priority 1 --parent "$E2" --no-inherit-labels --title "$1" \
  --labels agentic-run:phase ${2:+--deps "$2"}; }
P0=$(mkp zero); P1=$(mkp one); P2=$(mkp two "$P1"); P3=$(mkp three "$P2,$P0")
RD() { B ready --parent "$E2" --label agentic-run:phase --json | jq -r '[.[].title]|join(" ")'; }
is "ready is every open, unblocked descendant, oldest first" "zero one" "$(RD)"
B update "$P0" --status blocked >/dev/null
is "a blocked status is not ready" "one" "$(RD)"
B update "$P0" --status open >/dev/null
B update "$P1" --status closed >/dev/null
is "closing a blocker readies what waited on it" "zero two" "$(RD)"
B dep remove "$P3" "$P2" >/dev/null; is "dep remove exits 0" "0" "$?"
B dep remove "$P3" "$P2" >/dev/null; is "and again, with nothing to remove" "0" "$?"
B update "$P0" --status closed >/dev/null
is "a removed link no longer blocks" "two three" "$(RD)"
B dep add "$P3" "$P2" >/dev/null; is "dep add exits 0" "0" "$?"
B dep add "$P3" "$P2" >/dev/null
is "and adding the same link twice keeps one" "1" \
  "$(B show "$P3" --json | jq --arg b "$P2" '[.[0].dependencies[] | select(.id==$b)] | length')"
B dep add "$P3" arun-nope >/dev/null 2>&1; is "a missing id is exit 1" "1" "$?"
# P3 waits on P2, which waits on P1: P1 waiting on P3 closes the loop.
B dep add "$P1" "$P3" >/dev/null 2>"$T/err"; is "a link that closes a cycle is refused" "1" "$?"
has "as bd words it" "would create a cycle" "$(cat "$T/err")"
B dep add "$P2" "$P3" >/dev/null 2>&1; is "and so is a two-issue cycle" "1" "$?"
B dep add "$P1" "$P3" --type related >/dev/null; is "a related link is not a cycle" "0" "$?"
B dep add "$P1" "$P3" >/dev/null 2>"$T/err"; is "a link already there with another type is refused" "1" "$?"
has "naming both types" 'already exists with type "related" (requested "blocks")' "$(cat "$T/err")"
B dep add "$P1" "$P1" >/dev/null 2>&1; is "an issue cannot depend on itself" "1" "$?"
B dep add "$P1" "$E2" >/dev/null 2>"$T/err"; is "nor on its own parent" "1" "$?"
has "which it already waits on" "already a child of $E2" "$(cat "$T/err")"
B dep add "$E2" "$P1" >/dev/null 2>"$T/err"; is "and a parent cannot be blocked by its child" "1" "$?"
has "saying why" "cannot be blocked by its descendant" "$(cat "$T/err")"
# bd cascades a parent's open blockers to its descendants; a parent's own blocked
# status does not.
W1=$(B create --silent --title w1)
B dep add "$E2" "$W1" >/dev/null
is "a parent waiting on an open issue readies none of its children" "" "$(RD)"
B update "$W1" --status closed >/dev/null
B update "$E2" --status blocked >/dev/null
is "a parent whose status is blocked still readies them" "two" "$(RD)"
B update "$E2" --status open >/dev/null
is "ready leaves out an issue outside --parent" "" \
  "$(B ready --parent "$E2" --json | jq -r '.[] | select(.id=="'"$E"'") | .id')"
B note "$E2" "hello" >/dev/null; B note "$E2" "again" >/dev/null
is "note appends to notes" "hello
again" "$(B show "$E2" --json | jq -r '.[0].notes')"
is "no comments is an empty array" "[]" "$(B comments "$P2" --json | jq -c .)"
has "and says so as text" "No comments on $P2" "$(B comments "$P2")"
B comments add "$P2" '{"findings":[{"fid":"F1"}]}' >/dev/null; is "comments add exits 0" "0" "$?"
B comments add "$P2" 'two
lines' >/dev/null
is "comments are text, oldest first" '["{\"findings\":[{\"fid\":\"F1\"}]}","two\nlines"]' \
  "$(B comments "$P2" --json | jq -c '[.[].text]')"
is "each with bd's fields" "author,created_at,id,issue_id,text" \
  "$(B comments "$P2" --json | jq -r '.[0] | keys | join(",")')"
has "the text form carries the comment" '"findings"' "$(B comments "$P2")"
is "show counts them, and says it left them out" "2 true" \
  "$(B show "$P2" --json | jq -r '.[0] | "\(.comment_count) \(.comments_omitted)"')"
B comments arun-nope --json >/dev/null 2>&1; is "comments on a missing id is exit 1" "1" "$?"
B close "$P3" >/dev/null 2>&1; is "close refuses an issue with an open blocker" "1" "$?"
B close "$E2" >/dev/null 2>&1; is "and a parent with open children" "1" "$?"
# bd closes what it can and exits 0 when any of the ids closed; a missing id fails the
# whole call before anything closes.
Q1=$(B create --silent --title q1); Q2=$(B create --silent --title q2); Q3=$(B create --silent --title q3)
B close "$Q1" "$P3" "$Q2" >/dev/null 2>"$T/err"; is "close with one refusal among several exits 0" "0" "$?"
is "and closes the rest" "closed open closed" "$(B show "$Q1" "$P3" "$Q2" --json | jq -r '[.[].status]|join(" ")')"
has "saying which it refused" "cannot close blocked issue: $P3" "$(cat "$T/err")"
B close "$P3" "$E2" >/dev/null 2>&1; is "close with every id refused is exit 1" "1" "$?"
B close "$Q3" arun-nope >/dev/null 2>&1; is "close with a missing id is exit 1" "1" "$?"
is "and closes nothing" "open" "$(B show "$Q3" --json | jq -r '.[0].status')"
B close --force "$E2" >/dev/null 2>&1; is "close --force closes it anyway" "0" "$?"
is "with bd's reason" "closed Closed" "$(B show "$E2" --json | jq -r '.[0] | "\(.status) \(.close_reason)"')"
B delete "$P0" --force >/dev/null; is "delete --force exits 0" "0" "$?"
B show "$P0" --json >/dev/null 2>&1; is "and the issue is gone" "1" "$?"
is "with its links" "" "$(B show "$P3" --json | jq -r --arg z "$P0" '.[0].dependencies[] | select(.id==$z) | .id')"

echo "== --json on the verbs that write"
J=$(B create --json --silent --title "both")
is "create --json wins over --silent, as in bd" "both 1" "$(jq -r '"\(.title) \(.schema_version)"' <<<"$J")"
JI=$(jq -r .id <<<"$J")
is "update --json is an array of what it changed" "$JI in_progress true" \
  "$(B update "$JI" --json --status in_progress | jq -r '.[0] | "\(.id) \(.status) \(has("started_at"))"')"
is "started_at survives a move back to open" "true" "$(B update "$JI" --json --status open | jq '.[0] | has("started_at")')"
is "dep add --json says what it added" "added blocks" \
  "$(B dep add "$JI" "$T1" --json | jq -r '"\(.status) \(.type)"')"
is "a refusal under --json is a JSON error on stdout" "1 resolving arun-nope: no issue found matching \"arun-nope\"" \
  "$(OUT=$(B note arun-nope --json x 2>/dev/null); echo "$? $(jq -r .error <<<"$OUT")")"
BD_FAKE_REFUSAL_LOG="$T/dj.log" B delete "$JI" --json >/dev/null 2>&1
is "delete --json without --force (bd's preview) is unsupported" "64" "$?"
BD_FAKE_REFUSAL_LOG="$T/dj.log" B delete "$JI" "$T1" --force --json >/dev/null 2>&1
is "and so is delete --json with several ids" "64" "$?"
is "delete --force --json with one id" "$JI 1" "$(B delete "$JI" --force --json | jq -r '"\(.deleted) \(.dependencies_removed)"')"

echo "== gate and audit"
G=$(B gate create --type=gh:pr --blocks "$P3" --await-id 7 | sed -n 's/^✓ Created gate \([^ ]*\) .*/\1/p')
[[ "$G" =~ ^arun-[0-9a-z]+$ ]]; check "gate create names a top-level gate" $? "$G"
J=$(B show "$P3" --json | jq -c --arg g "$G" '.[0].dependencies[] | select(.id==$g)')
is "it blocks the task as a gate issue" "gate blocks gh:pr 7 open" \
  "$(jq -r '"\(.issue_type) \(.dependency_type) \(.await_type) \(.await_id) \(.status)"' <<<"$J")"
B update "$P2" --status closed --force >/dev/null
is "an open gate keeps the task out of ready" "" "$(RD)"
H=$(B gate create --type human --blocks "$P2" --reason "why not" | sed -n 's/^✓ Created gate \([^ ]*\) .*/\1/p')
is "a human gate's reason is in its description" "Ad-hoc gate blocking $P2

Reason: why not" "$(B show "$H" --json | jq -r '.[0].description')"
is "and it has no await_id" "false" "$(B show "$H" --json | jq '.[0] | has("await_id")')"
is "gate list has the open gates" "$(printf "%s\n" "$G" "$H" | sort | paste -sd" " -)" "$(B gate list --json | jq -r '[.[].id] | sort | join(" ")')"
is "gates are not in list" "" "$(B list --all --limit 0 --json | jq -r '.[] | select(.issue_type=="gate") | .id')"
B gate resolve "$G" --reason "merged" >/dev/null; is "gate resolve exits 0" "0" "$?"
is "and closes the gate with the reason" "closed merged" "$(B show "$G" --json | jq -r '.[0] | "\(.status) \(.close_reason)"')"
B gate resolve "$G" >/dev/null; is "resolving it again is not an error" "0" "$?"
is "a resolved gate leaves gate list" "$H" "$(B gate list --json | jq -r '[.[].id] | join(" ")')"
is "and ready again" "three" "$(RD)"
B audit record --kind tier --issue-id "$E2" --response small --tool-name agentic-run >/dev/null 2>&1
is "audit record without BD_AUDIT_ENABLED is refused" "1" "$?"
ID=$(BD_AUDIT_ENABLED=1 B audit record --kind tier --issue-id "$E2" --response small --tool-name agentic-run)
[[ "$ID" =~ ^int-[0-9a-f]{32}$ ]]; check "with it, it prints the entry id" $? "$ID"
is "and appends one line to .beads/interactions.jsonl" "tier $E2 small agentic-run $ID" \
  "$(jq -r '"\(.kind) \(.issue_id) \(.response) \(.tool_name) \(.id)"' "$R/.beads/interactions.jsonl")"

echo "== --readonly"
fake_root "$T/ro"
RO="$T/ro"
BR() { bd -C "$RO" "$@"; }
RA=$(BR create --silent --type task --title ro-a --labels a); RB=$(BR create --silent --type task --title ro-b)
BR dep add "$RB" "$RA" >/dev/null
sum() { cksum < "$RO/.bd-fake.json"; }
BEFORE=$(sum)
is "a read passes" "0" "$(BR --readonly list --json >/dev/null 2>&1; echo $?)"
is "and prints what it prints without the flag" "$(BR list --json --limit 1)" "$(BR --readonly list --limit 1 --json)"
is "the flag is valid after -C" "0" "$(bd -C "$RO" --readonly list --json >/dev/null 2>&1; echo $?)"
is "and after the verb, where bd takes it" "0" "$(BR list --json --readonly >/dev/null 2>&1; echo $?)"
is "twice is once" "0" "$(BR --readonly --readonly list --json >/dev/null 2>&1; echo $?)"
for call in "show $RA --json" "ready --json" "info --json" "comments $RA --json" "gate list --json"; do
  # shellcheck disable=SC2086 # call is split on purpose
  BR --readonly $call >/dev/null 2>&1; is "--readonly $call reads" "0" "$?"
done
for call in "create --silent --title w" "create --json --title w" "update $RA --status in_progress" "update $RA --json --status closed"
do
  # shellcheck disable=SC2086
  ERR=$(BR --readonly $call 2>&1 >"$T/ro.out"); RC=$?
  verb=${call%% *}
  is "--readonly $call is exit 1" "1" "$RC"
  is "saying so, as bd words it" "Error: operation '$verb' is not allowed in read-only mode" "$ERR"
  is "and prints nothing on stdout" "" "$(cat "$T/ro.out")"
done
for call in "close $RA" "close $RA --json" "delete $RA --force" "delete $RA" "delete $RA --force --json" "note $RA hi" "note $RA --json hi" \
            "gate create --type human --blocks $RA" "gate create --type human --blocks $RA --json" "gate resolve $RA" \
            "dep add $RA $RB --json" "dep remove $RB $RA" "dep remove $RB $RA --json" "update $RA"; do
  # shellcheck disable=SC2086
  ERR=$(BR --readonly $call 2>&1 >"$T/ro.out"); RC=$?
  is "--readonly $call is exit 1" "1" "$RC"
  is "with bd's message, never a JSON error on stdout" "" "$(cat "$T/ro.out")"
  [[ "$ERR" == "Error: operation '"*"' is not allowed in read-only mode" ]]; check "and on stderr: $ERR" $? "$ERR"
done
is "comments add is bd's 'comment add'" "Error: operation 'comment add' is not allowed in read-only mode" \
  "$(BR --readonly comments add "$RA" hi 2>&1)"
is "none of them wrote anything" "$BEFORE" "$(sum)"
BR --readonly=false create --silent --title w >/dev/null; is "--readonly=false writes" "0" "$?"
BR --readonly=0 --readonly=true create --silent --title w >/dev/null 2>&1; is "the last --readonly wins, true" "1" "$?"
BR --readonly=true --readonly=F create --silent --title w >/dev/null 2>&1; is "and false" "0" "$?"
for v in 1 t T TRUE true True; do
  BR --readonly=$v create --silent --title w >/dev/null 2>&1; is "--readonly=$v is true" "1" "$?"
done
ERR=$(BR --readonly=maybe list --json 2>&1 >/dev/null); is "--readonly=maybe is exit 1" "1" "$?"
is "worded as bd words it" 'Error: invalid argument "maybe" for "--readonly" flag: strconv.ParseBool: parsing "maybe": invalid syntax' "$ERR"
BR --readonly= list --json >/dev/null 2>&1; is "and so is an empty value" "1" "$?"
BD_AUDIT_ENABLED=1 BR --readonly audit record --kind tier >/dev/null 2>&1; is "audit record is not a write bd blocks" "0" "$?"
BR --readonly audit record --kind tier >/dev/null 2>&1; is "and is refused without the env, as ever" "1" "$?"
mkdir -p "$T/ro-init"
(cd "$T/ro-init" && bd --readonly init --quiet --prefix ri >/dev/null 2>&1); is "init is not blocked either" "0" "$?"
BD_FAKE_REFUSAL_LOG="$T/ro-97.log" bd --readonly -C "$T/nostore" create --silent --title x >/dev/null 2>&1
is "a write on a root with no store is still 97" "97" "$?"
BD_FAKE_REFUSAL_LOG="$T/ro-64.log" BR --readonly frobnicate >/dev/null 2>&1; is "an unknown verb is still 64" "64" "$?"
BD_FAKE_LOG="$T/ro.log" BR --readonly list --json >/dev/null
is "BD_FAKE_LOG records the argv as given, --readonly in it" '["-C","'"$RO"'","--readonly","list","--json"]' "$(jq -c .argv "$T/ro.log")"
(cd / && bd --readonly --version >/dev/null 2>&1); is "--readonly --version works outside the fence" "0" "$?"

echo "== read-only from BD_READONLY and .beads/config.yaml"
unset BD_READONLY
WROTE() { BR create --silent --title w >/dev/null 2>&1; echo $?; } # 0 written, 1 refused
for v in 1 t T TRUE true True; do
  is "BD_READONLY=$v refuses a write" "1" "$(BD_READONLY=$v WROTE)"
done
for v in 0 f F FALSE false False yes no maybe tRuE 01 " true" "true "; do
  is "BD_READONLY='$v' is off, with no error" "0" "$(BD_READONLY=$v WROTE)"
done
is "BD_READONLY empty is unset" "0" "$(BD_READONLY= WROTE)"
ERR=$(BD_READONLY=1 BR create --silent --title w 2>&1 >"$T/ro.out")
is "BD_READONLY=1 says what --readonly says" "Error: operation 'create' is not allowed in read-only mode" "$ERR"
is "and prints nothing on stdout" "" "$(cat "$T/ro.out")"
BEFORE=$(sum)
BD_READONLY=true BR note "$RA" hi >/dev/null 2>&1; is "BD_READONLY=true refuses a note" "1" "$?"
is "and writes nothing" "$BEFORE" "$(sum)"
for call in "list --json" "show $RA --json" "count --json" "count --by-label --json" "ready --json" "gate list --json"; do
  # shellcheck disable=SC2086
  BD_READONLY=1 BR $call >/dev/null 2>&1; is "BD_READONLY=1 $call reads" "0" "$?"
done
BD_READONLY=maybe BR list --json >/dev/null 2>&1; is "a bad BD_READONLY never errors, on a read" "0" "$?"
is "BD_READONLY=1 --readonly=false writes" "0" "$(BD_READONLY=1 BR --readonly=false create --silent --title w >/dev/null 2>&1; echo $?)"
is "BD_READONLY=1 --readonly writes nothing" "1" "$(BD_READONLY=1 BR --readonly create --silent --title w >/dev/null 2>&1; echo $?)"
is "BD_READONLY=0 --readonly is refused" "1" "$(BD_READONLY=0 BR --readonly create --silent --title w >/dev/null 2>&1; echo $?)"
is "BD_READONLY=1 and --readonly=F, the flag wins, after the verb too" "0" \
  "$(BD_READONLY=1 BR create --silent --title w --readonly=F >/dev/null 2>&1; echo $?)"
BD_READONLY=1 BR --readonly=maybe list --json >/dev/null 2>&1; is "a bad --readonly value is still exit 1 under the env" "1" "$?"
BD_READONLY=1 BR audit record --kind tier >/dev/null 2>&1; rc=$?
is "audit record is not blocked by the env, so only its own env check refuses it" "1" "$rc"
is "audit record with BD_AUDIT_ENABLED passes under the env" "0" "$(BD_READONLY=1 BD_AUDIT_ENABLED=1 BR audit record --kind tier >/dev/null 2>&1; echo $?)"
BD_FAKE_REFUSAL_LOG="$T/ro-97b.log" BD_READONLY=1 bd -C "$T/nostore" create --silent --title x >/dev/null 2>&1
is "BD_READONLY on a root with no store is still 97" "97" "$?"
BD_FAKE_REFUSAL_LOG="$T/ro-64b.log" BD_READONLY=1 BR frobnicate >/dev/null 2>&1; is "and an unknown verb is still 64" "64" "$?"
mkdir -p "$T/ro-init2"
(cd "$T/ro-init2" && BD_READONLY=1 bd init --quiet --prefix rj >/dev/null 2>&1); is "init is not blocked by the env" "0" "$?"

CFG="$RO/.beads/config.yaml"; CFG0=$(cat "$CFG")
cfg() { printf '%s\n%s\n' "$CFG0" "$1" > "$CFG"; }
cfg 'readonly: true'; is "'readonly: true' in config.yaml refuses a write" "1" "$(WROTE)"
is "and reads pass" "0" "$(BR list --json >/dev/null 2>&1; echo $?)"
is "with the same message" "Error: operation 'create' is not allowed in read-only mode" "$(BR create --silent --title w 2>&1 >/dev/null)"
is "and the env ranks above it: BD_READONLY=0 writes" "0" "$(BD_READONLY=0 WROTE)"
is "BD_READONLY=maybe writes, an invalid env value is off and not 'unset'" "0" "$(BD_READONLY=maybe WROTE)"
is "BD_READONLY empty falls through to the file" "1" "$(BD_READONLY= WROTE)"
is "--readonly=false ranks above the file" "0" "$(BR --readonly=false create --silent --title w >/dev/null 2>&1; echo $?)"
for line in 'readonly: 1' 'readonly: t' 'readonly: "true"' 'readonly: True' 'readonly: TRUE' 'Readonly: true' 'readonly: true  # worker sandbox'; do
  cfg "$line"; is "'$line' refuses" "1" "$(WROTE)"
done
for line in 'readonly: false' 'readonly: yes' 'readonly: maybe' 'readonly: 0' 'readonly:true' 'read-only: true' '# readonly: true' 'dolt2:
  readonly: true'; do
  cfg "$line"; is "'${line//$'\n'/ }' writes" "0" "$(WROTE)"
done
cfg 'readonly: false'; is "BD_READONLY=1 ranks above 'readonly: false'" "1" "$(BD_READONLY=1 WROTE)"
TAB=$'\t'
for line in "readonly: true${TAB}# c" 'readonly : true' 'readonly   :   true' '"readonly": true' "'readonly': true" '"readonly" : "true"' "readonly:${TAB}true" 'readonly: "1"' "readonly: 'T'" 'READONLY: true' "readonly${TAB}: true" "readonly ${TAB}:${TAB}true"; do
  cfg "$line"; is "'${line//$TAB/<TAB>}' refuses" "1" "$(WROTE)"
done
cfgfirst() { printf '%s\n%s\n' "$1" "$CFG0" > "$CFG"; }
BOM=$'\xef\xbb\xbf'
cfgfirst "${BOM}readonly: true"; is "a BOM on the first line of the file: 'readonly: true' refuses" "1" "$(WROTE)"
cfgfirst "${BOM}# c"$'\n'"readonly: true"; is "a BOM before a comment on the first line: the key below refuses" "1" "$(WROTE)"
cfgfirst "${BOM}readonly: false"; is "a BOM on the first line: 'readonly: false' writes" "0" "$(WROTE)"
cfg "${BOM}readonly: true"; is "a BOM on any later line is no BOM: bd reads that key as another, so it writes" "0" "$(WROTE)"
for line in 'readonly: no' 'readonly: off' 'readonly: n' 'readonly: Yes' 'readonly: Null' 'readonly: NULL' 'readonly: ""' "readonly: ''" 'readonly: "yes"' 'readonly: "false"' 'readonly: on' 'readonly: y' 'readonly: [true]' 'readonly: true#c' 'readonly: "0"' 'readonly: "2"' 'readonly: ~' 'readonly: null' '"readonly":true' "readonly: false${TAB}# true" 'other: 2'; do
  cfg "$line"; is "'$line' writes" "0" "$(WROTE)"
done
for line in 'readonly:' 'readonly: ' 'readonly: # c' $'readonly:\n  true' $'readonly: # c\n  true' 'readonly: .inf' 'readonly: .nan' 'readonly: -.inf' 'readonly: +.nan' 'readonly: .5' 'readonly: banana' 'readonly: "banana"' 'readonly: "\x31"' '"readonly": "\x31"' "readonly: 'x'" 'readonly: 00' 'readonly: -0' 'readonly: !!bool true' 'readonly: 2' 'readonly: 1.0' 'readonly: 0x1' 'readonly: -1' 'readonly: 0.0' 'readonly: &a true' 'readonly: *a' 'readonly: | true' '"readonly": 2' "readonly : 2${TAB}# c"; do
  cfg "$line"; : > "$T/cfg64.log"
  BD_FAKE_REFUSAL_LOG="$T/cfg64.log" BR create --silent --title w >/dev/null 2>&1; is "'$line' is 64 on a write" "64" "$?"
  is "and is logged as unsupported" "1" "$(grep -c 'unsupported (.*readonly' "$T/cfg64.log")"
  BD_FAKE_REFUSAL_LOG="$T/cfg64.log" BR list --json >/dev/null 2>&1; is "and on a read" "64" "$?"
  is "and a flag ranks above it" "0" "$(BR --readonly=false create --silent --title w >/dev/null 2>&1; echo $?)"
  is "and so does BD_READONLY" "0" "$(BD_READONLY=0 WROTE)"
done
cfgfirst "${BOM}readonly: 2"; : > "$T/cfg64.log"
BD_FAKE_REFUSAL_LOG="$T/cfg64.log" BR create --silent --title w >/dev/null 2>&1; is "a BOM on the first line: 'readonly: 2' is 64 too" "64" "$?"
for line in $'# caf\xe9\nreadonly: false' $'# caf\xe9\nreadonly: true' $'readonly: true\n# caf\xe9' $'readonly: 2\n# caf\xe9' $'readonly: true\n\xff\xfe'; do
  cfg "$line"; ERR=$(BR list --json 2>&1 >/dev/null); is "non-UTF-8 config.yaml: a read exits 0 with nothing on stderr" "0:" "$?:$ERR"
  is "and a write goes through: the whole file is ignored" "0" "$(WROTE)"
done
printf '%s\n' "$CFG0" > "$CFG"
is "with the line gone it writes again" "0" "$(WROTE)"

echo "== count"
fake_root "$T/cnt"
CR="$T/cnt"
C() { bd -C "$CR" "$@"; }
mk() { C create --silent "$@"; }
CE=$(mk --type epic --priority 1 --title E --labels a,b)
mk --type task --priority 2 --title T1 --labels a >/dev/null
CT2=$(mk --type bug --priority 0 --title T2 --labels b,c); C close "$CT2" >/dev/null
mk --type task --priority 2 --title T3 --labels a,b --status in_progress >/dev/null
CA=$(mk --type bug --priority 0 --title A --labels x,y)
mk --type task --priority 3 --title B --labels y,z --status blocked >/dev/null
mk --type chore --priority 4 --title C >/dev/null
mk --type feature --priority 1 --title D --labels x --status deferred >/dev/null
CF=$(mk --type task --priority 2 --title F --labels x,y,z); C close "$CF" >/dev/null
C gate create --type human --blocks "$CA" >/dev/null
mk --parent "$CE" --title kid >/dev/null
cnt() { C count "$@" 2>&1 | jq -c .; }
is "count --json counts every issue, closed and gates included" '{"count":11,"schema_version":1}' "$(cnt --json)"
is "--status filters on the stored status" '{"count":6,"schema_version":1}' "$(cnt --json --status open)"
is "closed" '{"count":2,"schema_version":1}' "$(cnt --json --status closed)"
is "a status nothing has is 0, not an error" '{"count":0,"schema_version":1}' "$(cnt --json --status nonsense)"
is "an empty --status is no filter" '{"count":11,"schema_version":1}' "$(cnt --json --status '')"
is "--status=blocked" '{"count":1,"schema_version":1}' "$(cnt --json --status=blocked)"
is "--label" '{"count":3,"schema_version":1}' "$(cnt --json --label x)"
is "--label twice is AND" '{"count":2,"schema_version":1}' "$(cnt --json --label x --label y)"
is "--label x,y is AND too" '{"count":2,"schema_version":1}' "$(cnt --json --label x,y)"
is "a label nothing has" '{"count":0,"schema_version":1}' "$(cnt --json --label x --label nope)"
is "--label with --status" '{"count":1,"schema_version":1}' "$(cnt --json --label x --status closed)"
is "--type" '{"count":5,"schema_version":1}' "$(cnt --json --type task)"
is "a gate is a type like any other" '{"count":1,"schema_version":1}' "$(cnt --json --type gate)"
is "--by-status: groups sorted by name, total the matching issues" \
  '{"groups":[{"count":1,"group":"blocked"},{"count":2,"group":"closed"},{"count":1,"group":"deferred"},{"count":1,"group":"in_progress"},{"count":6,"group":"open"}],"schema_version":1,"total":11}' \
  "$(cnt --json --by-status)"
is "--by-priority names a group P<n>" \
  '{"groups":[{"count":2,"group":"P0"},{"count":2,"group":"P1"},{"count":5,"group":"P2"},{"count":1,"group":"P3"},{"count":1,"group":"P4"}],"schema_version":1,"total":11}' \
  "$(cnt --json --by-priority)"
is "--by-type" \
  '{"groups":[{"count":2,"group":"bug"},{"count":1,"group":"chore"},{"count":1,"group":"epic"},{"count":1,"group":"feature"},{"count":1,"group":"gate"},{"count":5,"group":"task"}],"schema_version":1,"total":11}' \
  "$(cnt --json --by-type)"
is "--by-label counts an issue under each of its labels, and the unlabeled under (no labels)" \
  '{"groups":[{"count":2,"group":"(no labels)"},{"count":4,"group":"a"},{"count":4,"group":"b"},{"count":1,"group":"c"},{"count":3,"group":"x"},{"count":3,"group":"y"},{"count":2,"group":"z"}],"schema_version":1,"total":11}' \
  "$(cnt --json --by-label)"
is "a filter narrows the groups and the total" \
  '{"groups":[{"count":1,"group":"closed"},{"count":1,"group":"deferred"},{"count":1,"group":"open"}],"schema_version":1,"total":3}' \
  "$(cnt --json --by-status --label x)"
is "--by-label --label x lists every label of the matches, x too" \
  '{"groups":[{"count":3,"group":"x"},{"count":2,"group":"y"},{"count":1,"group":"z"}],"schema_version":1,"total":3}' \
  "$(cnt --json --by-label --label x)"
is "--by-status with --status keeps that status" '{"groups":[{"count":6,"group":"open"}],"schema_version":1,"total":6}' \
  "$(cnt --json --by-status --status open)"
for by in status priority type label; do
  is "--by-$by with no match is an empty groups, not null" '{"groups":[],"schema_version":1,"total":0}' "$(cnt --json --by-$by --label nope)"
done
OUT=$(C count --by-status --by-type --json 2>/dev/null); RC=$?
is "two --by-* flags is exit 1" "1" "$RC"
is "with a JSON error on stdout" '{"error":"only one --by-* flag can be specified","schema_version":1}' "$(jq -c . <<<"$OUT")"
is "--by-status=false is no grouping" '{"count":11,"schema_version":1}' "$(cnt --json --by-status=false)"
is "--readonly count is a read" '{"count":11,"schema_version":1}' "$(bd --readonly -C "$CR" count --json | jq -c .)"
is "the caller's own shape" '{"groups":[{"count":1,"group":"closed"},{"count":1,"group":"deferred"},{"count":1,"group":"open"}],"schema_version":1,"total":3}' \
  "$(bd --readonly -C "$CR" count --label x --by-status --json | jq -c .)"
C count --status >/dev/null 2>&1; is "--status needs a value, as bd says (exit 1)" "1" "$?"
BADS=("--assignee a" "--no-assignee" "--by-assignee" "--priority 1" "--priority-min 1" "--label-any a" "--no-labels" "--title t" \
           "--title-contains t" "--desc-contains t" "--notes-contains t" "--empty-description" "--id x" "--include-infra" \
           "--updated-after 2020-01-01" "--updated-before 2020-01-01" "--created-after +6h" "--created-before nonsense" "--closed-after 2026-02-30" \
           "--closed-before 2026-03-11T12:00:00" "--created-after 20260311" "-s open" "-l a" "-p 1" "-t task" "extra" \
           "--bogus")
for bad in "${BADS[@]}"; do
  # shellcheck disable=SC2086
  BD_FAKE_REFUSAL_LOG="$T/count64.log" C count --json $bad >/dev/null 2>&1; is "count $bad is refused, 64" "64" "$?"
done
BD_FAKE_REFUSAL_LOG="$T/count64.log" C count >/dev/null 2>&1; is "count without --json is refused (bd's text formatter), 64" "64" "$?"
BD_FAKE_REFUSAL_LOG="$T/count64.log" C count --by-status >/dev/null 2>&1; is "so is --by-status without it" "64" "$?"
is "every one of those is on the refusal log" "$((${#BADS[@]} + 2))" "$(wc -l < "$T/count64.log" | tr -d ' ')"
BD_FAKE_REFUSAL_LOG="$T/count97.log" bd -C "$T/nostore" count --json >/dev/null 2>&1; is "count on a root with no store is 97" "97" "$?"
is "count --json changes nothing" "true" "$(a=$(cksum < "$CR/.bd-fake.json"); C count --json --by-label >/dev/null; [[ $a == "$(cksum < "$CR/.bd-fake.json")" ]] && echo true)"

echo "== count date filters"
# BD_FAKE_NOW is the fake's own clock (not bd's): the stamp on everything written while it is set.
fake_root "$T/dts"
DR="$T/dts"
D() { bd -C "$DR" "$@"; }
at() { local t="$1"; shift; BD_FAKE_NOW="$t" D "$@"; }
DA=$(at 2026-03-10T12:00:00Z create --silent --title A --labels x)
DB=$(at 2026-03-11T12:00:00Z create --silent --title B --labels x,y)
DC=$(at 2026-03-12T12:00:00Z create --silent --title C --labels y)
DD=$(at 2026-03-13T12:00:00Z create --silent --title D)
at 2026-03-12T12:00:00Z close "$DB" >/dev/null
at 2026-03-14T12:00:00Z close "$DC" >/dev/null
is "BD_FAKE_NOW stamps created_at and closed_at" "2026-03-11T12:00:00Z 2026-03-12T12:00:00Z" \
  "$(D show "$DB" --json | jq -r '.[0] | "\(.created_at) \(.closed_at)"')"
is "and updated_at" "2026-03-14T12:00:00Z" "$(D show "$DC" --json | jq -r '.[0].updated_at')"
dc() { D count --json "$@" 2>&1 | jq -c '.count // .groups // .error'; }
is "--created-after is strict: an issue created at the bound is out" "3" "$(dc --created-after 2026-03-10T12:00:00Z)"
is "one second earlier it is in" "4" "$(dc --created-after 2026-03-10T11:59:59Z)"
is "--created-before is strict too" "1" "$(dc --created-before 2026-03-11T12:00:00Z)"
is "one second later it is in" "2" "$(dc --created-before 2026-03-11T12:00:01Z)"
is "--closed-after: only closed issues, strictly after" "1" "$(dc --closed-after 2026-03-12T12:00:00Z)"
is "--closed-after earlier takes both" "2" "$(dc --closed-after 2026-03-12T11:59:59Z)"
is "--closed-before is strict" "0" "$(dc --closed-before 2026-03-12T12:00:00Z)"
is "--closed-before takes the earlier one" "1" "$(dc --closed-before 2026-03-12T12:00:01Z)"
is "a never-closed issue is outside any closed bound" "0" "$(dc --closed-before 2999-01-01 --label x --status open)"
D update "$DB" --status open >/dev/null
is "reopening clears closed_at, so it leaves --closed-after" "1" "$(dc --closed-after 2000-01-01)"
at 2026-03-12T12:00:00Z close "$DB" >/dev/null
is "the two bounds of one field are a window" "2" "$(dc --created-after 2026-03-10T12:00:00Z --created-before 2026-03-13T12:00:00Z)"
is "an empty window is 0, not an error" "0" "$(dc --created-after 2999-01-01 --created-before 2000-01-01)"
is "created and closed bounds are AND" "1" "$(dc --created-after 2026-03-10T12:00:00Z --closed-before 2026-03-13T12:00:00Z)"
is "with --label" "1" "$(dc --created-after 2026-03-10T12:00:00Z --label y --label x)"
is "with --status" "1" "$(dc --created-after 2026-03-10T12:00:00Z --status closed --closed-before 2026-03-13T00:00:00Z)"
is "with --by-status" '[{"count":1,"group":"closed"},{"count":1,"group":"open"}]' "$(dc --created-after 2026-03-11T12:00:00Z --by-status --created-before 2026-03-14T00:00:00Z)"
is "--by-status after --closed-after counts the closed" '[{"count":2,"group":"closed"}]' "$(dc --closed-after 2026-03-01 --by-status)"
is "--by-label keeps the filter" '[{"count":1,"group":"x"},{"count":1,"group":"y"}]' "$(dc --created-before 2026-03-12T12:00:00Z --created-after 2026-03-10T12:00:00Z --by-label)"
is "--by-status with nothing matching is an empty groups" '[]' "$(dc --closed-after 2999-01-01 --by-status)"
is "the last of a repeated flag wins" "0" "$(dc --created-after 2000-01-01 --created-after 2999-01-01)"
is "--flag=value" "4" "$(dc --created-after=2000-01-01)"
is "an empty value is no filter" "4" "$(dc --created-after '' --closed-before '')"
is "a fraction on the bound is dropped, as bd drops it" "0" "$(dc --created-before 2026-03-10T12:00:00.5Z)"
is "and --created-after with one" "3" "$(dc --created-after 2026-03-10T12:00:00.999Z)"
is "an offset is the instant it names" "1" "$(dc --created-before 2026-03-11T07:00:00-05:00)"
is "equal instant, offset form: strict" "3" "$(dc --created-after 2026-03-10T07:00:00-05:00)"
is "+00:00 and -00:00 are Z" "3 3" "$(dc --created-after 2026-03-10T12:00:00+00:00) $(dc --created-after 2026-03-10T12:00:00-00:00)"
# A bare date is the start of that day in the caller's time zone, as bd reads it.
is "bare date, UTC: 2026-03-11 starts at 00:00Z" "3 1" "$(TZ=UTC dc --created-after 2026-03-11) $(TZ=UTC dc --created-before 2026-03-11)"
is "bare date, UTC+14: starts at 10:00Z the day before" "4 0" "$(TZ=Pacific/Kiritimati dc --created-after 2026-03-11) $(TZ=Pacific/Kiritimati dc --created-before 2026-03-11)"
is "bare date, UTC-11: starts at 11:00Z" "3 1" "$(TZ=Pacific/Pago_Pago dc --created-after 2026-03-11) $(TZ=Pacific/Pago_Pago dc --created-before 2026-03-11)"
is "--readonly count takes them too" "3" "$(bd --readonly -C "$DR" count --json --created-after 2026-03-10T12:00:00Z | jq -r .count)"
is "two --by-* flags is still bd's exit 1 with a date flag" "1" "$(D count --json --by-status --by-type --created-after 2000-01-01 >/dev/null 2>&1; echo $?)"
D count --json --created-after >/dev/null 2>&1; is "a date flag with no value is exit 1, as in bd" "1" "$?"
for bad in nonsense +6h -1d tomorrow 20260311 2026-03 2026-02-30 2026-13-01 2026-03-11T12:00 2026-03-11T12:00:00 "2026-03-11 12:00:00" \
           2026-03-11t12:00:00z 2026-03-11T12:00:00+0000 2026-03-11T12:00:00+05 2026-03-11T24:00:00Z 2026-03-11T23:59:60Z 12/11/2026 " 2026-03-11"; do
  BD_FAKE_REFUSAL_LOG="$T/dts64.log" D count --json --created-after "$bad" >/dev/null 2>&1
  is "--created-after '$bad' is refused, 64" "64" "$?"
done
is "every one of those is on the refusal log" "18" "$(wc -l < "$T/dts64.log" | tr -d ' ')"
for f in created-before closed-after closed-before; do
  BD_FAKE_REFUSAL_LOG="$T/dts64b.log" D count --json "--$f" nonsense >/dev/null 2>&1; is "--$f nonsense is refused, 64" "64" "$?"
done
BD_FAKE_REFUSAL_LOG="$T/dts64c.log" D count --created-after 2000-01-01 >/dev/null 2>&1; is "a date flag does not make text output supported" "64" "$?"
for bad in 2026-03-11 2026-03-11T12:00:00 2026-03-11T12:00:00.5Z 2026-03-11T12:00:00+00:00 nonsense; do
  BD_FAKE_REFUSAL_LOG="$T/now64.log" BD_FAKE_NOW="$bad" D create --silent --title never >/dev/null 2>&1
  is "BD_FAKE_NOW=$bad is refused, 64" "64" "$?"
done
is "and wrote nothing" "4" "$(D count --json | jq -r .count)"
is "BD_FAKE_NOW empty is the clock" "true" "$(BD_FAKE_NOW= D create --silent --title now >/dev/null && D list --json --all | jq -r '[.[] | select(.title=="now")][0].created_at | startswith("2026-03") | not')"
is "count changes nothing" "true" "$(a=$(cksum < "$DR/.bd-fake.json"); D count --json --created-after 2000-01-01 --by-label >/dev/null; [[ $a == "$(cksum < "$DR/.bd-fake.json")" ]] && echo true)"

echo "== BD_FAKE_NOW does not reorder list, ready and gate list"
# bd orders by priority, then created_at (list newest first, ready oldest first), then id; the
# fake used to order by insertion, which a stamped clock makes a different thing.
fake_root "$T/ord"
OR="$T/ord"
O() { bd -C "$OR" "$@"; }
oat() { local t="$1"; shift; BD_FAKE_NOW="$t" O "$@"; }
oat 2026-06-01T00:00:00Z create --silent --title first >/dev/null
oat 2026-01-01T00:00:00Z create --silent --title second >/dev/null
titles() { jq -c '[.[].title]'; }
is "list: the later created_at first, whatever the insertion order" '["first","second"]' "$(O list --json | titles)"
is "ready: the earlier created_at first" '["second","first"]' "$(O ready --json | titles)"
oat 2025-01-01T00:00:00Z create --silent --title oldp1 --priority 1 >/dev/null
oat 2027-01-01T00:00:00Z create --silent --title newp3 --priority 3 >/dev/null
is "list: priority outranks created_at" '["oldp1","first","second","newp3"]' "$(O list --json | titles)"
is "ready: so does it" '["oldp1","second","first","newp3"]' "$(O ready --json | titles)"
is "list --limit 1 keeps the head of that order" '["oldp1"]' "$(O list --json --limit 1 | titles)"
is "ready --limit 1 too" '["oldp1"]' "$(O ready --json --limit 1 2>/dev/null | titles)"
is "list --all keeps that order" '["oldp1","first","second","newp3"]' "$(O list --json --all | titles)"
for i in 1 2 3 4 5 6; do oat 2026-03-01T00:00:00Z create --silent --title "tie$i" >/dev/null; done
tie() { jq -c '[.[] | select(.title | startswith("tie")) | .id] | . == sort'; }
is "list: a tie on created_at is ordered by id, as bd does" "true" "$(O list --json | tie)"
is "ready: so is it" "true" "$(O ready --json | tie)"
is "and the ties sit between the newer and the older" '["oldp1","first","tie","second","newp3"]' \
  "$(O list --json | jq -c '[.[].title | if startswith("tie") then "tie" else . end] | [.[0], .[1], .[2], .[-2], .[-1]]')"
is "ready, likewise" '["oldp1","second","tie","first","newp3"]' \
  "$(O ready --json | jq -c '[.[].title | if startswith("tie") then "tie" else . end] | [.[0], .[1], .[2], .[-2], .[-1]]')"
OE=$(oat 2026-02-01T00:00:00Z create --silent --type epic --title ep)
for i in 1 2 3 4 5 6 7 8 9 10 11; do oat 2026-02-02T00:00:00Z create --silent --parent "$OE" --title "kid$i" >/dev/null; done
is "children tie by id as a string: .1 .10 .11 .2" '[".1",".10",".11",".2",".3",".4",".5",".6",".7",".8",".9"]' \
  "$(O list --json --parent "$OE" | jq -c --arg e "$OE" '[.[].id | ltrimstr($e)]')"
is "ready, the same" '[".1",".10",".11",".2",".3",".4",".5",".6",".7",".8",".9"]' \
  "$(O ready --json --parent "$OE" | jq -c --arg e "$OE" '[.[].id | ltrimstr($e)]')"
OG1=$(oat 2026-04-01T00:00:00Z create --silent --title g1); OG2=$(oat 2026-04-01T00:00:00Z create --silent --title g2)
OG3=$(oat 2026-04-01T00:00:00Z create --silent --title g3)
GA=$(BD_FAKE_NOW=2026-09-01T00:00:00Z O gate create --type human --blocks "$OG1" | sed -n 's/^✓ Created gate \([^ ]*\) .*/\1/p')
GB=$(BD_FAKE_NOW=2026-05-01T00:00:00Z O gate create --type human --blocks "$OG2" | sed -n 's/^✓ Created gate \([^ ]*\) .*/\1/p')
GC=$(BD_FAKE_NOW=2026-07-01T00:00:00Z O gate create --type human --blocks "$OG3" | sed -n 's/^✓ Created gate \([^ ]*\) .*/\1/p')
is "gate list: the latest created_at first" "$GA $GC $GB" "$(O gate list --json | jq -r '[.[].id] | join(" ")')"

echo "== count date bounds outside years 0000-9999"
# bd exits 1 when an RFC3339 bound's UTC instant leaves the year range dolt stores; the
# fake refuses (64) instead of answering a count bd would not.
OB() { D count --json "$@" >/dev/null 2>&1; echo $?; }
for bad in 9999-12-31T23:59:59-23:59 9999-12-31T23:59:59-00:01 9999-12-31T23:59:00-00:01 0000-01-01T00:00:00+01:00 \
           0000-01-01T00:00:00+00:01 0000-01-01T00:00:01+00:01 0000-01-01T00:00:59.9+00:01; do
  for f in created-after created-before closed-after closed-before; do
    BD_FAKE_REFUSAL_LOG="$T/range64.log" D count --json "--$f" "$bad" >/dev/null 2>&1
    is "--$f $bad is refused, 64" "64" "$?"
  done
done
is "every one of those is on the refusal log" "28" "$(wc -l < "$T/range64.log" | tr -d ' ')"
for ok in 0000-01-01T00:00:00Z 0000-01-01T00:01:00+00:01 0000-01-01T00:00:00-00:01 9999-12-31T23:59:59Z 9999-12-31T23:58:59-00:01 \
          9999-12-31T23:59:59+23:59 0999-06-01T00:00:00Z; do
  is "--created-after $ok is answered" "0" "$(OB --created-after "$ok")"
done
is "0000-01-01T00:00:00Z reaches every issue" "$(D count --json | jq -r .count)" "$(D count --json --created-after 0000-01-01T00:00:00Z | jq -r .count)"
is "9999-12-31T23:59:59Z reaches none" "0" "$(D count --json --created-after 9999-12-31T23:59:59Z | jq -r .count)"
is "a bare date is not range-checked: bd answers 9999-12-31 in any zone" "0" "$(TZ=Pacific/Pago_Pago OB --created-after 9999-12-31)"

echo "== audit record follows BD_FAKE_NOW"
fake_root "$T/aud"
BD_AUDIT_ENABLED=1 BD_FAKE_NOW=2026-03-10T12:00:00Z bd -C "$T/aud" audit record --kind tier --issue-id x >/dev/null
is "created_at is the fixed clock, in the microsecond shape bd writes" "2026-03-10T12:00:00.000000Z" \
  "$(jq -r .created_at "$T/aud/.beads/interactions.jsonl")"
BD_AUDIT_ENABLED=1 bd -C "$T/aud" audit record --kind tier >/dev/null
is "and without it, the real clock, with microseconds" "true" \
  "$(tail -1 "$T/aud/.beads/interactions.jsonl" | jq -r '(.created_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}\\.[0-9]{6}Z$")) and (.created_at | startswith("2026-03-10") | not)')"
BD_AUDIT_ENABLED=1 BD_FAKE_REFUSAL_LOG="$T/aud64.log" BD_FAKE_NOW=nonsense bd -C "$T/aud" audit record --kind tier >/dev/null 2>&1
is "a malformed BD_FAKE_NOW is refused here too, 64" "64" "$?"
is "and wrote nothing" "2" "$(wc -l < "$T/aud/.beads/interactions.jsonl" | tr -d ' ')"

echo "== export"
fake_root "$T/ex"
X() { bd -C "$T/ex" "$@"; }
XE=$(X create --silent --type epic --title "e <&>" --labels a --metadata '{"k":"v"}')
XK=$(X create --silent --parent "$XE" --title kid)
XB=$(X create --silent --title blocked --deps "$XK")
X close "$XK" --reason done >/dev/null; X comments add "$XB" "a comment" >/dev/null
X gate create --type human --blocks "$XB" >/dev/null
ERR=$(X export -o "$T/ex.jsonl" 2>&1 >"$T/ex.out"); RC=$?
is "export -o exits 0" "0" "$RC"
is "with bd's summary on stderr" "Exported 4 issues to $T/ex.jsonl" "$ERR"
is "and nothing on stdout" "" "$(cat "$T/ex.out")"
is "one line per issue, closed and gates included: as many as count says" "$(X count --json | jq .count)" \
  "$(wc -l < "$T/ex.jsonl" | tr -d ' ')"
is "each line a compact record that starts with _type" '{"_type":"issue","id":' "$(head -c 22 "$T/ex.jsonl")"
is "HTML characters escaped, as Go does" "1" "$(grep -c 'e \\u003c\\u0026\\u003e' "$T/ex.jsonl")"
is "comments ride along; parent does not" "a comment|null|1" \
  "$(jq -r --arg b "$XB" 'select(.id == $b) | "\(.comments[0].text)|\(.parent)|\(.comment_count)"' "$T/ex.jsonl")"
is "dependencies list every link, the counts only blocking ones" "parent-child 0 1" \
  "$(jq -r --arg k "$XK" 'select(.id == $k) | "\(.dependencies[0].type) \(.dependency_count) \(.dependent_count)"' "$T/ex.jsonl")"
is "the file is 0644" "644" "$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$T/ex.jsonl")"
is "no temp file is left beside it" "" "$(ls -a "$T" | grep '^\.~')"
is "without -o the same lines go to stdout" "$(cat "$T/ex.jsonl")" "$(X export 2>/dev/null)"
is "-o '' is stdout too" "$(cat "$T/ex.jsonl")" "$(X export -o '' 2>/dev/null)"
is "--json changes nothing: JSONL, the summary on stderr" "0 " "$(X export --json -o "$T/ex2.jsonl" >"$T/ex.out" 2>/dev/null; echo "$? $(cat "$T/ex.out")")"
mkdir -p "$T/excwd"
(cd "$T/excwd" && bd -C "$T/ex" export --output=rel.jsonl 2>/dev/null)
[[ -s "$T/excwd/rel.jsonl" && ! -e "$T/ex/rel.jsonl" ]]; check "a relative -o is the cwd's, not -C's, as in bd" $?
ERR=$(X export -o "$T/nope/x.jsonl" 2>&1 >/dev/null); RC=$?
is "an unwritable path is exit 1" "1" "$RC"
# Go cleans the directory, so a // in $T is one / in the message.
WANT='^Error: failed to create output file: atomicfile: create temp: open /[^ ]*[^/]/nope/\.~x\.jsonl\.[0-9]+: no such file or directory$'
[[ "$ERR" =~ $WANT && "$ERR" != *//* ]]; check "in bd's words" $? "$ERR"
is "under --json the error is JSON on stdout" "1 true" \
  "$(OUT=$(X export --json -o "$T/nope/x.jsonl" 2>/dev/null); echo "$? $(jq '.error | startswith("failed to create output file")' <<<"$OUT")")"
ERR=$(X export -o 2>&1); RC=$?
is "-o with no value is exit 1, in bd's words" "1 Error: flag needs an argument: 'o' in -o" "$RC $ERR"
is "export is a read: --readonly passes" "0" "$(X --readonly export -o "$T/ex3.jsonl" 2>/dev/null; echo $?)"
for bad in "--all" "--include-memories" "--scrub" "-oFILE" "x"; do
  BD_FAKE_REFUSAL_LOG="$T/ex64.log" X export $bad >/dev/null 2>&1; is "export $bad is 64" "64" "$?"
done
if mkdir -p "$HOME/.bd-fake-never-$$" 2>/dev/null; then
  BD_FAKE_REFUSAL_LOG="$T/ex97.log" X export -o "$HOME/.bd-fake-never-$$/x.jsonl" >/dev/null 2>&1
  is "-o outside BD_FAKE_ALLOWED_ROOTS is refused, 97" "97" "$?"
  [[ ! -e "$HOME/.bd-fake-never-$$/x.jsonl" ]]; check "and writes nothing" $?
  rmdir "$HOME/.bd-fake-never-$$"
fi
fake_root "$T/ex0"
is "an empty store exports 0 issues to an empty file" "Exported 0 issues to $T/ex0.jsonl|0" \
  "$(bd -C "$T/ex0" export -o "$T/ex0.jsonl" 2>&1)|$(wc -c < "$T/ex0.jsonl" | tr -d ' ')"

echo "== flatten"
fake_root "$T/fl"
FLB() { bd -C "$T/fl" "$@"; }
fc() { FLB flatten --dry-run --json | jq .commit_count; }
is "a new store is at one commit" "1" "$(fc)"
is "so a dry run would not flatten it" "false" "$(FLB flatten --dry-run --json | jq .would_flatten)"
has "and says so" "Already flat (1 commit). Nothing to do." "$(FLB flatten --dry-run)"
is "--force on it is bd's 'already flat', exit 0" '0 {"commit_count":1,"message":"already flat","schema_version":1,"success":true}' \
  "$(OUT=$(FLB flatten --force --json); echo "$? $(jq -c . <<<"$OUT")")"
FI=$(FLB create --silent --title one)
is "each write is one commit" "2" "$(fc)"
FLB update "$FI" --status in_progress >/dev/null; FLB note "$FI" hi >/dev/null; FLB show "$FI" --json >/dev/null
is "and a read is none" "4" "$(fc)"
FLB update "$FI" >/dev/null; FLB gate resolve nope >/dev/null 2>&1
is "nor a write that changed nothing" "4" "$(fc)"
mkdir -p "$T/fl80"; (cd "$T/fl80" && BD_FAKE_COMMITS=80 bd init --quiet --prefix f)
F8() { bd -C "$T/fl80" "$@"; }
F8 create --silent --title kept >/dev/null
BEFORE=$(F8 list --json --all)
is "BD_FAKE_COMMITS starts init at that count" '{"commit_count":81,"dry_run":true,"initial_hash":"bdfake00000000000000000000000000","remote_refs":null,"schema_version":1,"size_before_bytes":0,"tags":null,"would_flatten":true}' \
  "$(F8 flatten --dry-run --json | jq -c .)"
is "the dry run as text" $'DRY RUN — Flatten preview\n\n  Commits:        81\n  Initial commit: bdfake00000000000000000000000000\n\n  Would squash 81 commits into 1.\n  Run with --force to proceed.' \
  "$(F8 flatten --dry-run)"
ERR=$(F8 flatten 2>&1 >/dev/null); RC=$?
is "neither flag is exit 1, with bd's hint" $'1 Error: would squash 81 commits into 1 (irreversible)\nHint: Use --force to confirm or --dry-run to preview.' "$RC $ERR"
is "under --json it is a JSON error on stdout" '1 {"error":"would squash 81 commits into 1 (irreversible)","hint":"Use --force to confirm or --dry-run to preview.","schema_version":1}' \
  "$(OUT=$(F8 flatten --json 2>/dev/null); echo "$? $(jq -c . <<<"$OUT")")"
is "--force=false is neither flag" "1" "$(F8 flatten --force=false >/dev/null 2>&1; echo $?)"
is "--dry-run --force is the dry run" "true 81" "$(F8 flatten --dry-run --force --json | jq -r '"\(.dry_run) \(.commit_count)"')"
ERR=$(F8 --readonly flatten --force 2>&1 >"$T/fl.out"); RC=$?
is "--readonly flatten --force is refused" "1 Error: operation 'flatten' is not allowed in read-only mode" "$RC $ERR"
is "with nothing on stdout" "" "$(cat "$T/fl.out")"
is "so is neither flag under BD_READONLY" "1" "$(BD_READONLY=1 F8 flatten >/dev/null 2>&1; echo $?)"
is "a dry run is a read: --readonly passes" "81" "$(F8 --readonly flatten --dry-run --json | jq .commit_count)"
is "--force --json" '{"commits_after":1,"commits_before":81,"elapsed_ms":0,"freed_bytes":0,"gc_mode":"full","remote_refs_pruned":null,"schema_version":1,"size_after_bytes":0,"size_before_bytes":0,"success":true,"tags_anchoring":null}' \
  "$(F8 flatten --force --json | jq -c .)"
is "leaves the root commit and the squash, as bd's log counts them" "2" "$(bd -C "$T/fl80" flatten --dry-run --json | jq .commit_count)"
is "and every issue as it was" "$BEFORE" "$(F8 list --json --all)"
is "-f is --force" "2" "$(F8 flatten -f --json | jq .commits_before)"
is "--force as text" $'Flattening 2 commits...\n  Running full Dolt GC (all generations; can take minutes on large stores)...\n✓ Flattened 2 commits → 1\n  Store: 0 B → 0 B (freed 0 B)\n  Time: 0s' \
  "$(F8 flatten --force)"
mkdir -p "$T/fls"; (cd "$T/fls" && BD_FAKE_COMMITS=5 bd init --quiet --prefix s --server --external)
is "a store init'ed with --server has no sizes, as bd against a server measures none" '["commit_count","dry_run","initial_hash","remote_refs","schema_version","tags","would_flatten"]' \
  "$(bd -C "$T/fls" flatten --dry-run --json | jq -c keys)"
is "after --force either" "false" "$(bd -C "$T/fls" flatten --force --json | jq 'has("size_before_bytes") or has("freed_bytes")')"
is "nor a Store line in the text" "0" "$(bd -C "$T/fls" flatten --force | grep -c Store:)"
for bad in 0 -1 abc 1.5 " 3"; do
  mkdir -p "$T/flbad"; rm -f "$T/flbad/.bd-fake.json"
  (cd "$T/flbad" && BD_FAKE_REFUSAL_LOG="$T/fl64.log" BD_FAKE_COMMITS="$bad" bd init --quiet >/dev/null 2>&1)
  is "BD_FAKE_COMMITS='$bad' is refused, 64" "64" "$?"
done
[[ ! -e "$T/flbad/.bd-fake.json" ]]; check "and makes no store" $?
for bad in "x --force" "--all" "--force -v"; do
  BD_FAKE_REFUSAL_LOG="$T/fl64.log" F8 flatten $bad >/dev/null 2>&1; is "flatten $bad is 64" "64" "$?"
done
BD_FAKE_REFUSAL_LOG="$T/fl97.log" bd -C "$T/nostore" flatten --dry-run >/dev/null 2>&1
is "a root with no store is 97" "97" "$?"
python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); del d["commits"]; json.dump(d, open(sys.argv[1], "w"))' "$T/fl/.bd-fake.json"
is "a store from before 0.2.4 reads as one commit" "1" "$(fc)"
FLB note "$FI" again >/dev/null
is "and counts on from there" "2" "$(fc)"

echo "== a required contract cannot be skipped"
# CI sets BD_FAKE_REQUIRE_CONTRACT=1, so a broken bd or dolt install fails the run
# instead of passing it on the fake's own tests alone.
mkdir -p "$T/nobd-bin"; ln -s "$(command -v python3)" "$(command -v jq)" "$T/nobd-bin/"
OUT=$(env -u BD_FAKE_REQUIRE_CONTRACT PATH="$T/nobd-bin:/usr/bin:/bin" bash "$_TESTLIB_DIR/contract_test.sh" 2>&1)
is "with no bd and no dolt the contract skips, exit 0" "0" "$?"
OUT=$(env PATH="$T/nobd-bin:/usr/bin:/bin" BD_FAKE_REQUIRE_CONTRACT=1 bash "$_TESTLIB_DIR/contract_test.sh" 2>&1)
is "with BD_FAKE_REQUIRE_CONTRACT=1 it is exit 1" "1" "$?"
has "saying why" "BD_FAKE_REQUIRE_CONTRACT" "$OUT"
OUT=$(env PATH="$T/nobd-bin:/usr/bin:/bin" BD_FAKE_REQUIRE_CONTRACT=1 bash "$_TESTLIB_DIR/run.sh" --list 2>&1)
has "and run.sh runs it rather than skipping it" "contract_test.sh" "$OUT"

echo "== its JSON is the json module's, byte for byte, without importing it"
OUT=$(python3 -IS - "$BD_FAKE" <<'PY' 2>&1
import json, runpy, sys
ns = runpy.run_path(sys.argv[1], run_name="bd_fake")
fast, bad = ns["json"], []
nan, inf = float("nan"), float("inf")
values = ["plain", "é<>& ", 3, -0.0, 1e300, nan, -inf, 10**30, True, None, [], {},
          {"a": [1, 2.5, {"é": "\"\\\n\x00\ud800"}, [[]], {}], "ü": {"k": None}, "": "x"}]
kwargs = [{}, {"ensure_ascii": False}, {"indent": 2, "ensure_ascii": False},
          {"separators": (",", ":")}, {"ensure_ascii": False, "separators": (",", ":")}]
for v in values:
    for kw in kwargs:
        if fast.dumps(v, **kw) != json.dumps(v, **kw):
            bad.append("dumps %r %r" % (v, kw))
def outcome(f, s):
    try:
        return repr(f(s))
    except Exception as e:
        return "%s: %s" % (type(e).__name__, e)
texts = [json.dumps(v, **kw) for v in values for kw in kwargs] + [
    " {} \n", "[1,", "{} x", "﻿{}", "", "  ", "NaN", "1e400", "-", '"\\ud800"', '"a\nb"',
    '{"a":1,"a":2}', "[" * 100000]
for s in texts:
    if outcome(fast.loads, s) != outcome(json.loads, s):
        bad.append("loads %r: %s vs %s" % (s[:40], outcome(fast.loads, s)[:80], outcome(json.loads, s)[:80]))
print("\n".join(bad) or "same")
PY
)
is "dumps and loads match json's, errors included" "same" "$OUT"
# json imports re, and re (with enum, functools and collections) was a third of a call's
# CPU. From 3.13, json's C encoder takes indent=, so every call can skip both.
if python3 -c 'import sys; sys.exit(sys.version_info < (3, 13))'; then
  ID=$(B create --silent --type task --priority 2 --title "imports") || ID=
  for args in "info" "list --json" "show $ID --json" "update $ID --status in_progress --json" \
              "comments add $ID hi --json" "gate list --json" "--readonly list --json" \
              "--readonly count --json" "count --by-label --json"; do
    # shellcheck disable=SC2086 # args is split on purpose
    OUT=$(python3 -X importtime -IS "$BD_FAKE" -C "$R" $args 2>&1 >/dev/null | grep -E '\| +(re|json)$')
    is "bd $args imports neither json nor re" "" "$OUT"
  done
else echo "  - python3 is before 3.13: json's own module is the path, so imports go unchecked"; fi

echo "== concurrent writers do not lose each other's writes"
for i in 1 2 3 4 5 6 7 8; do B create --silent --type task --priority 2 --title "c$i" >/dev/null & done; wait
is "eight parallel creates are eight issues" "8" "$(B list --json --limit 0 | jq '[.[] | select(.title|startswith("c"))] | length')"

report
