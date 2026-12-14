#!/usr/bin/env bash
# contract_test.sh — keeps bd-fake honest. One fixed script of bd calls, every verb and
# flag the fake implements, in the order a harness makes them, is played against the
# fake and against the real bd on a throwaway dolt server. Exit codes and JSON, with ids
# and the volatile fields normalized, must match.
#
# THE ONE SLOW TEST, and slow on purpose: it runs the real binary (a dolt server, and a
# Go binary opening a database on every call). Skipped, with the reason, when dolt or a
# real bd is not installed; with BD_FAKE_REQUIRE_CONTRACT=1 (as CI sets it) that skip
# fails the file instead.
#
# tests/contract/BD_VERSION is the bd version this contract last passed against. An
# installed bd of any other version fails the file, loudly, even when every step
# matches: a new bd is a re-probe, not a silent pass. BD_FAKE_ACCEPT_VERSION=1 rewrites
# the pin after a run where everything else is green.
#
# A difference is either the fake being wrong (fix bin/bd-fake) or bd having changed
# (re-probe, then fix the fake). Text output is compared only where a harness reads it.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/testlib.sh"
need python3 jq
export BD_DISABLE_METRICS=1

# The real binary: the first bd on PATH that is not the fake's.
REAL=""
IFS=: read -ra _PATHS <<<"$PATH"
for d in "${_PATHS[@]}"; do
  [[ -n "$d" && ! "$d" -ef "$_TESTLIB_BIN" && -x "$d/bd" && ! "$d/bd" -ef "$BD_FAKE" ]] || continue
  REAL="$d/bd"; break
done
if [[ -z "$REAL" ]] || ! command -v dolt >/dev/null 2>&1; then
  why="the contract needs a real bd and dolt; found bd='${REAL:-none}' dolt='$(command -v dolt || echo none)'"
  if [[ "${BD_FAKE_REQUIRE_CONTRACT:-}" == 1 ]]; then fail "BD_FAKE_REQUIRE_CONTRACT=1, and $why"
  else echo "  (skipped: $why)"; fi
  report; exit 0
fi
PIN_FILE="$_TESTLIB_DIR/contract/BD_VERSION"
PIN=$(tr -d '[:space:]' < "$PIN_FILE" 2>/dev/null)
REAL_VERSION=$("$REAL" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
echo "real: $("$REAL" --version 2>/dev/null | head -1) at $REAL; pinned: ${PIN:-none}"

T=$(mktemp -d "${TMPDIR:-/tmp}/bd-fake-contract-XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
# From a directory with no store above it: bd answers a call whose store it cannot
# find from the CALLER's database (gastownhall/beads#5756).
cd "$T" || exit 2
PORT=$(dolt_start "$$") || exit 2
mkdir -p "$T/realbin"; ln -s "$REAL" "$T/realbin/bd"

# Every step prints `### <label> rc=<n>` and then what is compared: JSON as bd printed
# it, or a line of facts drawn from text output. `### id <name> <value>` lines teach
# the normalizer which id is which.
step() { # <label> <kind: json|jq:<filter>|rc|first|count|db|has:<text>> <cmd...>; returns the command's rc
  local label="$1" kind="$2" out rc; shift 2
  out=$("$@" 2>/dev/null); rc=$?
  printf '### %s rc=%s\n' "$label" "$rc"
  case "$kind" in
    json)  printf '%s\n' "$out" ;;
    jq:*)  jq -c "${kind#jq:}" <<<"$out" ;;
    rc)    ;;
    first) printf '%s\n' "$out" | head -1 ;;
    count) jq length <<<"$out" ;;
    db)    grep -q '^Database: ' <<<"$out" && echo "has a Database line" ;;
    has:*) [[ "$out" == *"${kind#has:}"* ]] && echo "carries ${kind#has:}" ;;
  esac
  return "$rc"
}
idstep() { # <var> <label> <cmd...>: a json step whose output's .id is set in <var>, by name
  local _out _rc _id
  _out=$("${@:3}" 2>/dev/null); _rc=$?
  _id=$(jq -r .id <<<"$_out" 2>/dev/null)
  printf '### %s rc=%s\n%s\n### id %s %s\n' "$2" "$_rc" "$_out" "$1" "$_id"
  printf -v "$1" '%s' "$_id"
}
errstep() { # <label> <cmd...>: a step whose compared text is the first `Error:` line on stderr
  local label="$1" err rc; shift
  err=$("$@" 2>&1 >/dev/null); rc=$?
  printf '### %s rc=%s\n%s\n' "$label" "$rc" "$(grep -m1 '^Error:' <<<"$err")"
  return "$rc"
}
jsonlstep() { # <label> <cmd...>: JSONL on stdout, compared as one array
  local label="$1" out rc; shift
  out=$("$@" 2>/dev/null); rc=$?
  printf '### %s rc=%s\n%s\n' "$label" "$rc" "$(jq -sc . <<<"$out")"
  return "$rc"
}
flatstep() { # <label> <cmd...>: stdout and stderr, with flatten's counts, hash, sizes and time masked
  local label="$1" out rc; shift
  out=$("$@" 2>&1); rc=$?
  printf '### %s rc=%s\n' "$label" "$rc"
  sed -E 's/[0-9]+ commits/N commits/g; s/(Commits: +)[0-9]+/\1N/; s/(Initial commit: ).*/\1<hash>/;
    s/(Store: ).*/\1<sizes>/; s/(Time: ).*/\1<time>/' <<<"$out"
  return "$rc"
}
calls() { # <root>
  local R="$1" E T1 T2 T3 T4 T5 G H X J1 J2 J3 J4 J6 J7 G3
  B() { bd -C "$R" "$@"; }
  in_dir() { local d="$1"; shift; (cd "$d" && "$@"); }
  mkdir -p "$R"
  # Past a failed init, every call below would be answered from whatever database bd
  # falls back to (gastownhall/beads#5756), so the side stops here instead.
  step init rc in_dir "$R" bd init --non-interactive --init-if-missing --skip-agents --skip-hooks \
    --prefix arun --server --external --server-host 127.0.0.1 --server-port "$PORT" \
    --server-user root --database "t_contract_$$_${RANDOM}" && [[ -f "$R/.beads/metadata.json" ]] || {
    echo "### INIT FAILED in $R"; return 1; }
  step info db B info
  E=$(B create --silent --type epic --priority 1 --title "agentic-run o/r#7" \
    --labels "agentic-run,agentic-run:run,agentic-run:state:starting" \
    --metadata '{"run_kind":"run","origin":"issue","repo_nwo":"o/r","issue_number":"7"}' 2>/dev/null)
  echo "### id E $E"
  mkp() { B create --silent --type task --priority 1 --parent "$E" --no-inherit-labels "$@" 2>/dev/null; }
  T1=$(mkp --title "agentic-run build (round 1)" --labels "agentic-run,agentic-run:phase,agentic-run:state:pending" \
    --metadata '{"run_kind":"phase","phase":"build","round":"1","phase_index":"1"}')
  echo "### id T1 $T1"
  T2=$(mkp --deps "$T1" --title "agentic-run self-review (round 1)" \
    --labels "agentic-run,agentic-run:phase,agentic-run:state:pending" \
    --metadata '{"run_kind":"phase","phase":"self-review","round":"1","phase_index":"2"}')
  echo "### id T2 $T2"
  T3=$(mkp --deps "$T2,$T1" --title "agentic-run handoff (round 1)" \
    --labels "agentic-run,agentic-run:phase,agentic-run:state:pending" \
    --metadata '{"run_kind":"phase","phase":"handoff","round":"1","phase_index":"8"}')
  echo "### id T3 $T3"
  T4=$(B create --silent --type task --priority 2 --parent "$E" --title "inherits its labels" 2>/dev/null)
  echo "### id T4 $T4"
  step "show epic" json B show "$E" --json
  step "show a chained task" json B show "$T3" --json
  step "show two" json B show "$T1" "$T2" --json
  step "list phases" json B list --json --label agentic-run:phase --parent "$E" --all
  step "list by metadata" json B list --json --label agentic-run:run --limit 0 \
    --metadata-field origin=issue --metadata-field issue_number=7
  step "list by a metadata miss" json B list --json --label agentic-run:run --limit 0 --metadata-field origin=pr
  step "ready" json B ready --parent "$E" --label agentic-run:phase --json
  step "set metadata" rc B update "$T1" --set-metadata a=1 --set-metadata 'b=x=y' --set-metadata c=007 \
    --set-metadata d=true --set-metadata 'e={"k":1}' --set-metadata f= --set-metadata g=1e3 \
    --set-metadata 'pr_url=https://github.com/o/r/pull/99' --append-notes "[2026-01-01T00:00:00Z] one"
  step "unset metadata" rc B update "$T1" --append-notes "two" --unset-metadata a --unset-metadata never
  step "move a state label" rc B update "$T1" --remove-label agentic-run:state:pending \
    --add-label agentic-run:state:running --status open
  step "show the written task" json B show "$T1" --json
  step "list by a numeric and a boolean value" json B list --json --parent "$E" --metadata-field g=1000 \
    --metadata-field d=true
  step "set edge values" rc B update "$T1" --set-metadata n=null --set-metadata m=-3 --set-metadata f=2.5 \
    --set-metadata 's= 7 ' --set-metadata big=9007199254740993
  step "show edge values" json B show "$T1" --json
  for mf in s=7 's= 7 ' n=null m=-3 f=2.5 big=9007199254740993; do
    step "list by $mf" json B list --json --all --parent "$E" --metadata-field "$mf"
  done
  step "close past an open blocker" rc B update "$T2" --status closed
  step "close a parent with open children" rc B update "$E" --status closed
  step "--force past both" rc B update "$T2" --status closed --force
  step "show forced" json B show "$T2" --json
  step "reopen it" rc B update "$T2" --status open
  step "block" rc B update "$T1" --status blocked
  step "ready with the head blocked" json B ready --parent "$E" --label agentic-run:phase --json
  step "close the head" rc B update "$T1" --status closed
  step "ready after it" json B ready --parent "$E" --label agentic-run:phase --json
  step "list without --all" json B list --json --parent "$E"
  step "list by type" json B list --json --all --type epic
  step "list by a type nothing has" json B list --json --all --type bug
  step "reopen" rc B update "$T1" --status open
  step "show reopened" json B show "$T1" --json
  step "close it again" rc B update "$T1" --status closed
  step note rc B note "$E" "Loop round 2 opened; handoff now waits on $T2."
  step "no comments" json B comments "$T2" --json
  step "no comments, as text" "has:No comments" B comments "$T2"
  step "comments add" rc B comments add "$T2" '{"review_id":1,"findings":[{"fid":"F1","title":"t"}]}'
  step "comments" json B comments "$T2" --json
  step "comments, as text" 'has:"findings"' B comments "$T2"
  step "dep remove" rc B dep remove "$T3" "$T2"
  step "dep remove, nothing there" rc B dep remove "$T3" "$T2"
  step "dep add" rc B dep add "$T3" "$T2"
  step "dep add a missing id" rc B dep add "$T3" arun-nope
  step "dep add the same link again" rc B dep add "$T3" "$T2"
  step "dep add closing a cycle" rc B dep add "$T1" "$T3"
  step "dep add a two-issue cycle" rc B dep add "$T2" "$T3"
  step "dep add self" rc B dep add "$T1" "$T1"
  step "dep add on its own parent" rc B dep add "$T1" "$E"
  step "dep add a parent on its child" rc B dep add "$E" "$T1"
  step "dep add related" rc B dep add "$T1" "$T4" --type related
  step "dep add over it as blocks" rc B dep add "$T1" "$T4"
  step "show after the refused links" json B show "$T1" "$T3" "$E" --json
  G=$(B gate create --type=gh:pr --blocks "$T3" --await-id 2584 2>/dev/null | sed -n 's/^✓ Created gate \([^ ]*\) .*/\1/p')
  echo "### id G $G"
  step "gate create, as text" first B gate create --type=human --blocks "$T2" --reason "scope-creep: 9 files"
  H=$(B gate list --json 2>/dev/null | jq -r --arg g "$G" '[.[] | select(.id != $g)][0].id')
  echo "### id H $H"
  step "show a gated task" json B show "$T3" --json
  step "show a gate" json B show "$G" "$H" --json
  step "gate list" json B gate list --json
  step "list leaves gates out" json B list --json --all --limit 0
  step "ready with a gate open" json B ready --parent "$E" --label agentic-run:phase --json
  step "gate resolve" rc B gate resolve "$G"
  step "gate resolve with a reason" rc B gate resolve "$H" --reason "moot: o/r#99 merged"
  step "gate resolve again" rc B gate resolve "$G"
  step "gate list after" json B gate list --json
  step "show resolved gates" json B show "$G" "$H" --json
  step "ready with the gate resolved" json B ready --parent "$E" --label agentic-run:phase --json
  W=$(B create --silent --type task --priority 2 --title "the epic waits on this" 2>/dev/null)
  echo "### id W $W"
  step "dep add the epic on it" rc B dep add "$E" "$W"
  step "ready with the parent waiting" json B ready --parent "$E" --label agentic-run:phase --json
  step "dep remove it" rc B dep remove "$E" "$W"
  step "parent status blocked" rc B update "$E" --status blocked
  step "ready with the parent's status blocked" json B ready --parent "$E" --label agentic-run:phase --json
  step "parent status open" rc B update "$E" --status open
  step "show found and missing" json B show "$T1" arun-nope --json
  step "show missing and found" json B show arun-nope "$T1" --json
  step "bd close past an open blocker" rc B close "$T3"
  step "bd close a parent with open children" rc B close "$E"
  step "close every id refused" rc B close "$T3" "$E"
  step "close with a missing id" rc B close "$W" arun-nope
  step "show it still open" json B show "$W" --json
  step "close several, one refused" rc B close "$T3" "$T2"
  step "show what closed" json B show "$T2" "$T3" --json
  step "reopen the one that closed" rc B update "$T2" --status open
  step "update several, one missing" rc B update "$W" arun-nope "$T3" --set-metadata multi=1
  step "update several, one refused" rc B update "$T3" "$W" --status closed
  step "show what updated" json B show "$W" "$T3" --json
  step "audit without the env" rc B audit record --kind tier --issue-id "$E" --response small --tool-name agentic-run
  X=$(BD_AUDIT_ENABLED=1 B audit record --kind tier --issue-id "$E" --response "small: one file" \
    --tool-name agentic-run 2>/dev/null)
  echo "### audit id ${X//[0-9a-f]/h}"
  echo "### interactions rc=0"; jq -sc . "$R/.beads/interactions.jsonl"
  step "set-labels" rc B update "$E" --set-labels "agentic-run,agentic-run:run" --set-labels agentic-run:state:handed-off
  T5=$(B create --silent --type task --priority 1 --parent "$E" --no-inherit-labels --title doomed 2>/dev/null)
  echo "### id T5 $T5"
  step "note naming it" rc B note "$E" "waits on $T5"
  step "delete" rc B delete "$T5" --force
  step "show deleted" json B show "$T5" --json
  step "show what named it" json B show "$E" --json
  step "close --force a parent" rc B close --force "$E"
  step "close --force a task" rc B close --force "$T4"
  step "show closed" json B show "$E" "$T4" --json
  step "update a missing id" rc B update arun-nope --set-metadata a=b
  step "comments on a missing id" json B comments arun-nope --json
  step "info via --directory" db bd --directory "$R" info
  step "info via --directory=" db bd --directory="$R" info
  # Its values are the fake's own (no dolt path, no "direct" mode); its shape is bd's.
  step "info --json" 'jq:{keys: keys, issue_count, schema_version, config, path: (.database_path | type), mode: (.mode | type)}' \
    B info --json
  idstep J1 "create --json" B create --json --type task --priority 1 --title "made with --json" \
    --description "a description" --status in_progress --labels "x,y" --metadata '{"k":"v"}'
  step "show what --json created" json B show "$J1" --json
  idstep J2 "create --json --silent prints the JSON" B create --json --silent --title "both flags"
  idstep J3 "create --json, born closed" B create --json --title "born closed" --status closed
  idstep J4 "create --json, a child" B create --json --parent "$J1" --title kid --labels z
  step "update --json to in_progress" json B update "$J2" --json --status in_progress
  step "update --json back to open keeps started_at" json B update "$J2" --json --status open
  step "update --json with nothing to update" first B update "$J2" --json
  step "update --json several, one missing" json B update "$J2" arun-nope --json --set-metadata z=1
  step "update --json with every id refused" json B update "$J1" --json --status closed
  step "close --json --reason" json B close "$J4" --json --reason "done with it"
  step "show the reason" json B show "$J4" --json
  step "close --json a missing id" json B close "$J3" arun-nope --json
  step "dep add --json" json B dep add "$J2" "$J1" --json
  step "dep add --json again" json B dep add "$J2" "$J1" --json
  step "close --json past a blocker" json B close "$J2" --json
  step "dep add --json closing a cycle" json B dep add "$J1" "$J2" --json
  step "dep add --json a missing first id" json B dep add arun-nope "$J1" --json
  step "dep add --json a missing second id" json B dep add "$J1" arun-nope --json
  step "dep remove --json" json B dep remove "$J2" "$J1" --json
  step "dep remove --json, nothing there" json B dep remove "$J2" "$J1" --json
  step "dep remove --json a missing id" json B dep remove "$J2" arun-nope --json
  step "note --json" json B note "$J1" --json "a note"
  step "note --json a missing id" json B note arun-nope --json "x"
  step "comments add --json" json B comments add "$J1" --json "a comment"
  step "comments add --json a missing id" json B comments add arun-nope --json "x"
  idstep G3 "gate create --json" B gate create --type=gh:pr --blocks "$J1" --await-id 5 --reason "why" --json
  step "gate create --json a missing id" json B gate create --type human --blocks arun-nope --json
  step "gate resolve --json prints text" first B gate resolve "$G3" --json
  # bd rewrites a deleted id in the descriptions and notes of the issues linked to it,
  # and leaves titles, and every issue not linked to it, as they were.
  idstep J6 "create one that names another" B create --json --title "names $J2" --description "names $J2"
  idstep J7 "and one linked to it that names it" B create --json --title "waits on $J2" \
    --description "waits on $J2" --deps "$J2"
  step "delete without --force" rc B delete "$J6"
  step "deletes nothing" json B show "$J6" --json
  step "delete without --force, with a dependent" rc B delete "$J1"
  step "delete --force --json" json B delete "$J2" --force --json
  step "show the two that named it" json B show "$J6" "$J7" --json
  step "delete --force --json a missing id" json B delete arun-nope --force --json
  for p in 4 3 2 1 0; do
    echo "### id L$p $(B create --silent --type task --priority "$p" --title "lim $p" --labels lim 2>/dev/null)"
  done
  step "list --limit 2" json B list --json --label lim --limit 2
  step "ready --limit 2" json B ready --json --label lim --limit 2
  step "list everything" json B list --all --limit 0 --json
  # Named, because export compares them one by one.
  for i in $(seq 1 55); do
    echo "### id BULK$i $(B create --silent --type task --priority 3 --title "bulk $i" --labels bulk 2>/dev/null)"
  done
  step "list past 50 rows, captured" count B list --json --label bulk --all
  # count: every issue, closed and gates included; the groups are sorted by name.
  step "count" json B count --json
  step "count a label" json B count --json --label agentic-run
  step "count two labels is AND" json B count --json --label agentic-run --label agentic-run:phase
  step "count comma labels is AND" json B count --json --label agentic-run,agentic-run:phase
  step "count a label nothing has" json B count --json --label agentic-run --label nope
  step "count a status" json B count --json --status closed
  step "count a status nothing has" json B count --json --status nonsense
  step "count an empty status" json B count --json --status ""
  step "count a type" json B count --json --type task
  step "count the gates" json B count --json --type gate
  step "count by status" json B count --by-status --json
  step "count by priority" json B count --by-priority --json
  step "count by type" json B count --by-type --json
  step "count by label" json B count --by-label --json
  step "count by status, one label" json B count --by-status --label agentic-run:phase --json
  step "count by status, two labels" json B count --label agentic-run:run --label agentic-run:state:handed-off --by-status --json
  step "count by label, one label" json B count --by-label --label agentic-run:phase --json
  step "count by type, a status" json B count --by-type --status open --json
  step "count by priority, a type" json B count --by-priority --type task --json
  step "count by status, nothing matches" json B count --by-status --label nope --json
  step "count by label, nothing matches" json B count --by-label --label nope --json
  step "count by priority, nothing matches" json B count --by-priority --label nope --json
  step "count by type, nothing matches" json B count --by-type --label nope --json
  step "count by status=false" json B count --by-status=false --json
  step "count by two groupings" json B count --by-status --by-type --json
  step "count --status needs a value" rc B count --status
  # export: one JSON line per issue, closed and gates included, so as many lines as count says.
  # The summary is on stderr. A relative -o is the caller's cwd's, not -C's.
  jsonlstep "export to stdout" B export
  jsonlstep "export --json to stdout is still JSONL" B export --json
  OUT=$(B export -o "$R/export.jsonl" 2>&1 >/dev/null); RC=$?
  printf '### export -o rc=%s\n%s\n' "$RC" "${OUT//$R/<R>}"
  printf '### export -o, its lines rc=0\n%s\n' "$(jq -sc . "$R/export.jsonl")"
  printf '### export -o, as many lines as count rc=0\n%s\n' \
    "$([[ "$(wc -l < "$R/export.jsonl" | tr -d ' ')" == "$(B count --json | jq .count)" ]] && echo same)"
  mkdir -p "$R.cwd"
  OUT=$(in_dir "$R.cwd" bd -C "$R" export --output=export2.jsonl 2>&1 >/dev/null); RC=$?
  printf '### export --output= a relative path rc=%s\n%s\n' "$RC" "$OUT"
  printf '### and it lands in the cwd, not under -C rc=0\n%s\n' \
    "$(cmp -s "$R/export.jsonl" "$R.cwd/export2.jsonl" && [[ ! -e "$R/export2.jsonl" ]] && echo same)"
  OUT=$(B export -o "" 2>&1 >/dev/null); RC=$?
  printf '### export -o empty is stdout rc=%s\n%s\n' "$RC" "$OUT"
  step "export --json -o prints nothing on stdout" json B export --json -o "$R/export3.jsonl"
  step "export -o an unwritable path" 'jq:.error | sub("[.][0-9]+:"; ".N:")' B export --json -o "$T/nope/x.jsonl"
  OUT=$(B export -o "$T/nope/x.jsonl" 2>&1 >/dev/null); RC=$?
  printf '### export -o an unwritable path, as text rc=%s\n%s\n' "$RC" "$(sed -E 's/[.][0-9]+:/.N:/' <<<"$OUT")"
  step "export -o needs a value" rc B export -o
  step "readonly export" rc B --readonly export -o "$R/export4.jsonl"
  # count's date filters. A bound is strict on both sides (after is >, before is <), compared
  # at whole seconds (a fraction on the bound is dropped), and a bare date is local midnight.
  # The clocks here are the real ones, so the bounds are read off the issues: the same
  # offsets from each side's own created_at and closed_at. A label of their own isolates them.
  DB=$(B create --silent --title "dated, then closed" --labels dated,dated:b 2>/dev/null)
  echo "### id DB $DB"
  DO=$(B create --silent --title "dated, left open" --labels dated 2>/dev/null)
  echo "### id DO $DO"
  step "close the dated one" rc B close "$DB"
  CAT=$(B show "$DB" --json | jq -r '.[0].created_at'); XAT=$(B show "$DB" --json | jq -r '.[0].closed_at')
  at() { python3 -I -c 'import sys, datetime as d
t = d.datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ") + d.timedelta(seconds=int(sys.argv[2]))
print(t.strftime("%Y-%m-%dT%H:%M:%S") + sys.argv[3])' "$1" "$2" "${3:-Z}"; }
  for off in -1 0 1; do
    step "count created-after $off" json B count --json --label dated:b --created-after "$(at "$CAT" $off)"
    step "count created-before $off" json B count --json --label dated:b --created-before "$(at "$CAT" $off)"
    step "count closed-after $off" json B count --json --label dated --closed-after "$(at "$XAT" $off)"
    step "count closed-before $off" json B count --json --label dated --closed-before "$(at "$XAT" $off)"
  done
  step "count created-after, the issue's instant as an offset" json B count --json --label dated:b --created-after "$(at "$CAT" -18000 -05:00)"
  step "count created-before, a second past it as an offset" json B count --json --label dated:b --created-before "$(at "$CAT" -17999 -05:00)"
  step "count created-after +00:00" json B count --json --label dated:b --created-after "$(at "$CAT" 0 +00:00)"
  step "count created-after -00:00" json B count --json --label dated:b --created-after "$(at "$CAT" 0 -00:00)"
  step "count created-before, a fraction past it" json B count --json --label dated:b --created-before "$(at "$CAT" 0 .5Z)"
  step "count created-after, a fraction short of it" json B count --json --label dated:b --created-after "$(at "$CAT" -1 .999999Z)"
  step "count created-after, a fraction past it" json B count --json --label dated:b --created-after "$(at "$CAT" 0 .999Z)"
  step "count a date, after" json B count --json --label dated --created-after 2000-01-01
  step "count a date, nothing after" json B count --json --label dated --created-after 2999-01-01
  step "count a date, before" json B count --json --label dated --created-before 2999-01-01
  step "count a date, nothing before" json B count --json --label dated --created-before 2000-01-01
  step "count closed-after a date" json B count --json --label dated --closed-after 2000-01-01
  step "count closed-before a date" json B count --json --label dated --closed-before 2999-01-01
  step "count closed-after nothing" json B count --json --label dated --closed-after 2999-01-01
  step "count closed-before nothing" json B count --json --label dated --closed-before 2000-01-01
  # A bare date is midnight in the caller's zone: UTC+14 and UTC-11 cannot both read it as
  # UTC, so one of these two always tells the readings apart, whatever the time of day.
  CD=${CAT%%T*}; CN=$(at "$CAT" 86400); CN=${CN%%T*}
  step "count a bare date in UTC+14" json env TZ=Pacific/Kiritimati bd -C "$R" count --json --label dated:b --created-after "$CN"
  step "count a bare date in UTC-11" json env TZ=Pacific/Pago_Pago bd -C "$R" count --json --label dated:b --created-after "$CD"
  step "count a bare date in UTC" json env TZ=UTC bd -C "$R" count --json --label dated:b --created-after "$CD"
  step "count a bare date in UTC+14, before" json env TZ=Pacific/Kiritimati bd -C "$R" count --json --label dated:b --created-before "$CN"
  step "count a bare date in UTC-11, before" json env TZ=Pacific/Pago_Pago bd -C "$R" count --json --label dated:b --created-before "$CD"
  step "count a date window" json B count --json --label dated --created-after 2000-01-01 --created-before 2999-01-01
  step "count an empty window" json B count --json --label dated --created-after 2999-01-01 --created-before 2000-01-01
  step "count created and closed bounds" json B count --json --label dated --created-after 2000-01-01 --closed-after 2000-01-01
  step "count created-after, closed-before nothing" json B count --json --label dated --created-after 2000-01-01 --closed-before 2000-01-01
  step "count created-after, the last one wins" json B count --json --label dated --created-after 2000-01-01 --created-after 2999-01-01
  step "count created-after=" json B count --json --label dated --created-after=2000-01-01
  step "count an empty created-after" json B count --json --label dated --created-after ""
  step "count an empty closed-before" json B count --json --label dated --closed-before ""
  step "count created-after with a status" json B count --json --label dated --created-after 2000-01-01 --status closed
  step "count closed-after with a status that is open" json B count --json --label dated --closed-after 2000-01-01 --status open
  step "count created-after by status" json B count --json --label dated --created-after 2000-01-01 --by-status
  step "count closed-after by status" json B count --json --label dated --closed-after 2000-01-01 --by-status
  step "count closed-after nothing by status" json B count --json --label dated --closed-after 2999-01-01 --by-status
  step "count created-after by label" json B count --json --label dated --created-after 2000-01-01 --by-label
  step "count created-after by priority" json B count --json --label dated --created-after 2000-01-01 --by-priority
  step "count created-after by type" json B count --json --label dated --created-after 2000-01-01 --by-type
  step "count created-after by two groupings" json B count --json --created-after 2000-01-01 --by-status --by-type
  step "count created-after needs a value" rc B count --json --created-after
  step "count closed-before needs a value" rc B count --json --closed-before
  step "readonly count created-after" json B --readonly count --json --label dated --created-after 2000-01-01
  step "reopen the dated one" rc B update "$DB" --status open
  step "count closed-after, reopened" json B count --json --label dated --closed-after 2000-01-01
  # --readonly: a global flag; reads pass, writes are refused whatever else is wrong with them.
  step "readonly list" json B --readonly list --json --limit 1 --label agentic-run:run
  step "readonly list, flag after -C" json bd --readonly -C "$R" list --json --limit 1 --label agentic-run:run
  step "readonly list, flag last" json B list --json --limit 1 --label agentic-run:run --readonly
  step "readonly list --limit 0 --all" json bd --readonly -C "$R" list --limit 0 --all --json --label agentic-run:phase
  step "readonly show" json B --readonly show "$E" --json
  step "readonly ready" json B --readonly ready --json --parent "$E" --label agentic-run:phase
  step "readonly count" json B --readonly count --json
  step "readonly count by status" json bd --readonly -C "$R" count --label agentic-run:run --by-status --json
  step "readonly comments" json B --readonly comments "$T2" --json
  step "readonly gate list" json B --readonly gate list --json
  step "readonly=false list" rc B --readonly=false list --json --limit 1
  step "readonly=maybe" rc B --readonly=maybe list --json
  errstep "readonly=maybe says so" B --readonly=maybe list --json
  step "readonly=0 then =true" rc B --readonly=0 --readonly=true create --silent --title never
  step "readonly=true then =F, writes" rc B --readonly=true --readonly=F note "$E" "readonly=F wrote this"
  errstep "readonly create" B --readonly create --silent --title never
  errstep "readonly create --json" B --readonly create --json --title never
  errstep "readonly update" B --readonly update "$T1" --status open
  errstep "readonly update --json" B --readonly update "$T1" --json --status closed
  errstep "readonly update, nothing to update" B --readonly update "$T1"
  errstep "readonly close" B --readonly close "$T4"
  errstep "readonly close --json" B --readonly close "$T4" --json
  errstep "readonly delete" B --readonly delete "$T4"
  errstep "readonly delete --force" B --readonly delete "$T4" --force
  errstep "readonly delete --force --json" B --readonly delete "$T4" --force --json
  errstep "readonly note" B --readonly note "$E" never
  errstep "readonly note --json" B --readonly note "$E" --json never
  errstep "readonly comments add" B --readonly comments add "$E" never
  errstep "readonly gate create" B --readonly gate create --type human --blocks "$T4"
  errstep "readonly gate create --json" B --readonly gate create --type human --blocks "$T4" --json
  errstep "readonly gate resolve" B --readonly gate resolve "$G3"
  errstep "readonly dep add" B --readonly dep add "$T4" "$E" --type related
  errstep "readonly dep add --json" B --readonly dep add "$T4" "$E" --type related --json
  errstep "readonly dep remove" B --readonly dep remove "$T1" "$T4"
  errstep "readonly dep remove --json" B --readonly dep remove "$T1" "$T4" --json
  errstep "readonly write on a missing id" B --readonly note arun-nope never
  step "readonly close --json prints nothing on stdout" json B --readonly close "$T4" --json
  step "readonly note --json prints nothing on stdout" json B --readonly note "$E" --json never
  step "readonly gate create --json prints nothing on stdout" json B --readonly gate create --type human --blocks "$T4" --json
  step "readonly audit record, without the env" rc B --readonly audit record --kind tier
  step "readonly audit record, with it, is not blocked" rc env BD_AUDIT_ENABLED=1 bd --readonly -C "$R" audit record --kind tier --issue-id "$E"
  # BD_READONLY and `readonly:` in .beads/config.yaml: the same mode by two more routes. A
  # flag beats the env, the env beats the file, and an env value Go's ParseBool refuses is
  # "off" (it never errors, and does not fall through to the file); an empty one is unset.
  RENV() { env "BD_READONLY=$1" bd -C "$R" "${@:2}"; }
  for v in 1 true T True; do errstep "env BD_READONLY=$v create" RENV "$v" create --silent --title never; done
  errstep "env BD_READONLY=true note" RENV true note "$E" never
  errstep "env BD_READONLY=1 update --json" RENV 1 update "$T1" --json --status closed
  errstep "env BD_READONLY=1 close" RENV 1 close "$T4"
  errstep "env BD_READONLY=1 comments add" RENV 1 comments add "$E" never
  errstep "env BD_READONLY=1 dep add" RENV 1 dep add "$T4" "$E" --type related
  errstep "env BD_READONLY=1 gate create" RENV 1 gate create --type human --blocks "$T4"
  step "env BD_READONLY=1 list" json RENV 1 list --json --limit 1 --label agentic-run:run
  step "env BD_READONLY=true show" json RENV true show "$E" --json
  step "env BD_READONLY=1 count" json RENV 1 count --json
  step "env BD_READONLY=1 ready" json RENV 1 ready --json --parent "$E" --label agentic-run:phase
  step "env BD_READONLY=1 audit record is not blocked" rc env BD_READONLY=1 BD_AUDIT_ENABLED=1 bd -C "$R" audit record --kind tier --issue-id "$E"
  step "count after the env refusals" json B count --json
  for v in 0 false yes maybe tRuE 01 ""; do step "env BD_READONLY='$v' writes" rc RENV "$v" create --silent --title "env-$v"; done
  step "env BD_READONLY=1 --readonly=false writes" rc RENV 1 --readonly=false create --silent --title flag-beats-env
  errstep "env BD_READONLY=0 --readonly create" RENV 0 --readonly create --silent --title never
  errstep "env BD_READONLY=maybe --readonly create" RENV maybe --readonly create --silent --title never
  step "env BD_READONLY=1 --readonly=maybe" rc RENV 1 --readonly=maybe list --json
  step "count after the env writes" json B count --json
  CFG="$R/.beads/config.yaml"; CFG0=$(cat "$CFG")
  cfg() { printf '%s\n%s\n' "$CFG0" "$1" > "$CFG"; }
  cfg 'readonly: true'
  errstep "config readonly: true create" B create --silent --title never
  errstep "config readonly: true note" B note "$E" never
  errstep "config readonly: true update" B update "$T1" --status closed
  step "config readonly: true list" json B list --json --limit 1 --label agentic-run:run
  step "config readonly: true count" json B count --json
  step "config readonly: true audit record is not blocked" rc env BD_AUDIT_ENABLED=1 bd -C "$R" audit record --kind tier --issue-id "$E"
  step "config readonly: true, --readonly=false writes" rc B --readonly=false create --silent --title flag-beats-file
  step "config readonly: true, env BD_READONLY=0 writes" rc RENV 0 create --silent --title env0-beats-file
  step "config readonly: true, env BD_READONLY=maybe writes" rc RENV maybe create --silent --title envmaybe-beats-file
  errstep "config readonly: true, env BD_READONLY= is unset" RENV "" create --silent --title never
  for line in 'readonly: 1' 'readonly: t' 'readonly: "true"' 'readonly: True' 'readonly: TRUE' 'Readonly: true' 'readonly: true  # sandbox'; do
    cfg "$line"; errstep "config $line create" B create --silent --title never
  done
  for line in 'readonly: false' 'readonly: yes' 'readonly: maybe' 'readonly: 0' 'readonly:true' 'read-only: true'; do
    cfg "$line"; step "config $line writes" rc B create --silent --title "cfg-off"
  done
  TAB=$'\t'
  # Spellings of the key and the comment: valid YAML, so bd reads them.
  for line in "readonly: true${TAB}# c" 'readonly : true' 'readonly   :   true' '"readonly": true' "'readonly': true" '"readonly" : "true"' "readonly:${TAB}true" 'readonly: "1"' "readonly: 'T'" 'READONLY: true' "readonly${TAB}: true" "readonly ${TAB}:${TAB}true"; do
    cfg "$line"; errstep "config ${line//$TAB/<TAB>} create" B create --silent --title never
  done
  for line in 'readonly: no' 'readonly: off' 'readonly: n' 'readonly: Yes' 'readonly: Null' 'readonly: NULL' 'readonly: ""' "readonly: ''" 'readonly: "yes"' 'readonly: "false"' 'readonly: on' 'readonly: y' 'readonly: [true]' 'readonly: true#c' 'readonly: "0"' 'readonly: "2"' 'readonly: ~' 'readonly: null' '"readonly":true' "readonly: false${TAB}# true"; do
    cfg "$line"; step "config ${line//$TAB/<TAB>} writes" rc B create --silent --title "cfg-off"
  done
  # A BOM is skipped at the start of the file only; on a later line the key is another key.
  BOM=$'\xef\xbb\xbf'
  cfgfirst() { printf '%s\n%s\n' "$1" "$CFG0" > "$CFG"; }
  cfgfirst "${BOM}readonly: true"; errstep "config BOM first line readonly: true create" B create --silent --title never
  cfgfirst "${BOM}# c"$'\n'"readonly: true"; errstep "config BOM first line comment, readonly: true create" B create --silent --title never
  cfgfirst "${BOM}readonly: false"; step "config BOM first line readonly: false writes" rc B create --silent --title "cfg-off"
  cfg "${BOM}readonly: true"; step "config BOM on a later line writes" rc B create --silent --title "cfg-off"
  # bd ignores a config.yaml that is not valid UTF-8 whole, so a `readonly: true` in it too.
  for line in $'# caf\xe9\nreadonly: false' $'# caf\xe9\nreadonly: true' $'readonly: true\n# caf\xe9' $'readonly: true\n\xff\xfe'; do
    cfg "$line"
    step "config non-UTF-8 list" json B list --json --limit 1 --label agentic-run:run
    step "config non-UTF-8 count" json B count --json
    step "config non-UTF-8 writes" rc B create --silent --title "cfg-off"
  done
  cfg 'readonly: false'
  errstep "config readonly: false, env BD_READONLY=1 create" RENV 1 create --silent --title never
  printf '%s\n' "$CFG0" > "$CFG"
  step "config without it writes" rc B create --silent --title cfg-gone
  step "count after every readonly refusal" json B count --json
  step "the epic after them" json B show "$E" "$T1" "$T4" --json
  # Order: priority, then created_at (list newest first, ready oldest first), then id. The
  # fake takes its stamp from BD_FAKE_NOW as it creates; the real side, which ignores that
  # variable, is stamped afterwards in SQL. Ids are random on each side, so a tie is checked
  # as "sorted by id", not as a list of names.
  mkat() { # <when> <bd create args...>: the new id
    local when="$1" id; shift
    id=$(env BD_FAKE_NOW="$when" bd -C "$R" create --silent "$@" 2>/dev/null) || return 1
    [[ -e "$R/.bd-fake.json" ]] || bd -C "$R" sql \
      "update issues set created_at='$(sed 's/T/ /; s/Z//' <<<"$when")' where id='$id'" >/dev/null 2>&1
    printf '%s\n' "$id"
  }
  mkat 2030-06-01T00:00:00Z --title ord-first --labels ord >/dev/null
  mkat 2030-01-01T00:00:00Z --title ord-second --labels ord >/dev/null
  mkat 2029-01-01T00:00:00Z --title ord-oldp1 --priority 1 --labels ord >/dev/null
  mkat 2031-01-01T00:00:00Z --title ord-newp3 --priority 3 --labels ord >/dev/null
  for i in 1 2 3 4 5 6; do mkat 2030-03-01T00:00:00Z --title "ord-tie$i" --labels ord >/dev/null; done
  OE=$(mkat 2030-02-01T00:00:00Z --type epic --title ord-epic --labels ord)
  for i in 1 2 3 4 5 6 7 8 9 10 11; do mkat 2030-02-02T00:00:00Z --parent "$OE" --title "ord-kid$i" --no-inherit-labels --labels ordkid >/dev/null; done
  TIES='[.[] | .title | if startswith("ord-tie") then "ord-tie" else . end]'
  step "order: list, by priority, then newest first" "jq:$TIES" B list --json --label ord --limit 0
  step "order: ready, by priority, then oldest first" "jq:$TIES" B ready --json --label ord --limit 0
  step "order: list --limit 1" 'jq:[.[].title]' B list --json --label ord --limit 1
  step "order: ready --limit 2" 'jq:[.[].title]' B ready --json --label ord --limit 2
  step "order: list, ties are by id" 'jq:[.[] | select(.title | startswith("ord-tie")) | .id] | . == sort' B list --json --label ord --limit 0
  step "order: ready, ties are by id" 'jq:[.[] | select(.title | startswith("ord-tie")) | .id] | . == sort' B ready --json --label ord --limit 0
  step "order: list, children tie by id as a string" 'jq:[.[].id | sub("^.*[.]"; "")]' B list --json --label ordkid --limit 0
  step "order: ready, the same" 'jq:[.[].id | sub("^.*[.]"; "")]' B ready --json --label ordkid --limit 0
  mkgate() { # <when> <blocked id>: the new gate's id
    local when="$1" id; id=$(env BD_FAKE_NOW="$when" bd -C "$R" gate create --type human --blocks "$2" 2>/dev/null \
      | sed -n 's/^✓ Created gate \([^ ]*\) .*/\1/p')
    [[ -e "$R/.bd-fake.json" ]] || bd -C "$R" sql \
      "update issues set created_at='$(sed 's/T/ /; s/Z//' <<<"$when")' where id='$id'" >/dev/null 2>&1
    printf '%s\n' "$id"
  }
  GO1=$(mkat 2030-04-01T00:00:00Z --title ord-g1); GO2=$(mkat 2030-04-01T00:00:00Z --title ord-g2)
  GO3=$(mkat 2030-04-01T00:00:00Z --title ord-g3)
  GA=$(mkgate 2035-01-01T00:00:00Z "$GO1"); GB=$(mkgate 2035-01-01T00:00:00Z "$GO2"); GC=$(mkgate 2034-01-01T00:00:00Z "$GO3")
  for pair in "gate list order:[.[] | select(.id == \$a or .id == \$b or .id == \$c) | if .id == \$c then \"later\" else \"tie\" end]" \
              "gate list, ties are by id:[.[] | select(.id == \$a or .id == \$b) | .id] | . == sort"; do
    printf '### order: %s rc=0\n' "${pair%%:*}"
    B gate list --json | jq -c --arg a "$GA" --arg b "$GB" --arg c "$GC" "${pair#*:}"
  done
  # flatten, last: the commit count before one is whatever bd made it, so only its type is
  # compared; after one it is the root commit and the squash, 2 on both sides.
  step "flatten --dry-run --json" 'jq:{keys: keys, dry_run, would_flatten, remote_refs, tags, n: (.commit_count | type), h: (.initial_hash | test("^[0-9a-v]{32}$")), s: (.size_before_bytes | type)}' \
    B flatten --dry-run --json
  flatstep "flatten --dry-run" B flatten --dry-run
  step "flatten, neither flag" 'jq:{keys: keys, error: (.error | sub("[0-9]+"; "N")), hint}' B flatten --json
  flatstep "flatten, neither flag, as text" B flatten
  step "flatten --force=false" rc B flatten --force=false
  errstep "readonly flatten --force" B --readonly flatten --force
  errstep "readonly flatten, neither flag" B --readonly flatten
  step "readonly flatten --force --json prints nothing on stdout" json B --readonly flatten --force --json
  step "readonly flatten --dry-run reads" 'jq:.dry_run' B --readonly flatten --dry-run --json
  step "flatten --dry-run --force is the dry run" 'jq:.dry_run' B flatten --dry-run --force --json
  step "count before the flatten" json B count --json
  step "flatten --force --json" 'jq:{keys: keys, success, commits_after, gc_mode, remote_refs_pruned, tags_anchoring, n: (.commits_before | type), t: (.elapsed_ms | type), s: ([.size_before_bytes, .size_after_bytes, .freed_bytes] | map(type))}' \
    B flatten --force --json
  step "count after it" json B count --json
  step "flatten leaves two commits" 'jq:{commit_count, would_flatten}' B flatten --dry-run --json
  step "flatten again, as text" first B flatten --force
  flatstep "flatten again, every line" B flatten --force
  step "flatten -f --json" 'jq:.commits_before' B flatten -f --json
  B create --silent --title "after the flatten" >/dev/null 2>&1
  step "one create after it is one commit" 'jq:.commit_count' B flatten --dry-run --json
}

# BEADS_DIR or BEADS_DB in the caller's env would point the real bd at a store of
# the caller's instead of the throwaway one.
( unset BEADS_DIR BEADS_DB; calls "$T/fake" ) > "$T/fake.raw"; FRC=$?
( unset BEADS_DIR BEADS_DB; PATH="$T/realbin:$PATH"; calls "$T/real" ) > "$T/real.raw"; RRC=$?
if (( FRC != 0 || RRC != 0 )); then
  fail "bd init failed (fake rc=$FRC, real rc=$RRC); the contract stopped before any other call" \
    "$(grep -h -A3 '^### init' "$T/fake.raw" "$T/real.raw")"
  report; exit 1
fi

cat > "$T/norm.py" <<'PY'
import json, re, sys
VOLATILE = {"created_at", "updated_at", "closed_at", "started_at", "owner", "created_by", "author", "actor",
            "revision"}
# bd does not specify a list's order, so these
# are compared as sets.
SORTED = {"list phases", "list by metadata", "list leaves gates out", "list without --all",
          "list everything", "gate list", "gate list after", "list by a numeric and a boolean value",
          "readonly list", "readonly list, flag after -C", "readonly list, flag last",
          "readonly list --limit 0 --all", "readonly ready", "export to stdout",
          "export --json to stdout is still JSONL", "export -o, its lines"}
text = open(sys.argv[1]).read()
ids = re.findall(r"^### id (\S+) (\S+)$", text, re.M)
for name, ident in sorted(ids, key=lambda p: -len(p[1])):
    text = re.sub(r"(?<![\w.-])" + re.escape(ident) + r"(?!\.?\w)", "<%s>" % name, text)
text = re.sub(r"int-[0-9a-f]{32}", "<int>", text)
# A dependencies array is compared sorted: bd's own order is not stable (a gate added
# last is listed first on one issue and last on another), and nothing reads it.
def scrub(v):
    if isinstance(v, dict):
        return {k: ("<v>" if k in VOLATILE else
                    sorted(scrub(v[k]), key=lambda x: json.dumps(x, sort_keys=True))
                    if k == "dependencies" and isinstance(v[k], list) else
                    "<uuid>" if k == "id" and re.fullmatch(r"[0-9a-f-]{36}", str(v[k])) else scrub(v[k]))
                for k in v}
    if isinstance(v, list):
        return [scrub(x) for x in v]
    return v
out = []
for block in re.split(r"^(?=### )", text, flags=re.M):
    if not block.strip():
        continue
    head, _, body = block.partition("\n")
    label = re.sub(r"^### | rc=\d+$", "", head)
    body = body.strip()
    if body and body[0] in "[{":
        try:
            j = scrub(json.loads(body))
        except ValueError:
            out.append(head + "\n(unparseable) " + body)
            continue
        if label in SORTED and isinstance(j, list):
            j.sort(key=lambda x: json.dumps(x, sort_keys=True))
        body = json.dumps(j, indent=1, sort_keys=True, ensure_ascii=False)
    out.append(head + ("\n" + body if body else ""))
print("\n".join(out))
PY
python3 -I "$T/norm.py" "$T/fake.raw" > "$T/fake.norm"
python3 -I "$T/norm.py" "$T/real.raw" > "$T/real.norm"

echo "== the fake answers every call the way bd does"
[[ -f "$T/fake/.bd-fake.json" && ! -e "$T/real/.bd-fake.json" && -d "$T/real/.beads/dolt" ]] &&
  grep -q '^### id E arun-' "$T/real.raw"
check "each side ran on its own bd" $? "$(head -20 "$T/real.raw")"
is "and the real side's store is on the throwaway server" "server 127.0.0.1 $PORT" \
  "$(jq -r '"\(.dolt_mode) \(.dolt_server_host) \(.dolt_server_port)"' "$T/real/.beads/metadata.json" 2>&1)"
is "the same steps on both sides" "$(grep -c '^### ' "$T/real.norm")" "$(grep -c '^### ' "$T/fake.norm")"
D=$(diff -u "$T/real.norm" "$T/fake.norm"); RC=$?
check "and the same answer to each (- real, + fake)" $RC "$(head -150 <<<"$D")"
while IFS= read -r l; do
  lbl=${l#'### '}
  grep -qxF "$l" "$T/fake.norm"; check "$lbl" $?
done < <(grep '^### ' "$T/real.norm" | grep -v '^### id ')

echo "== a real bd pointed at a fake root fails closed and starts no server"
# What a case that execs the real binary past the fake reaches. The second pass drops
# metadata's port, which bd 1.3.0 already calls deprecated, to stand in for a bd that
# reads only the port file.
FR="$T/fenced"; mkdir -p "$FR"
(cd "$FR" && bd init --non-interactive --init-if-missing --skip-agents \
  --skip-hooks --prefix arun >/dev/null 2>&1)
for pass in "with both ports" "with the port file alone"; do
  if [[ "$pass" == *alone ]]; then
    jq 'del(.dolt_server_port)' "$FR/.beads/metadata.json" > "$T/m.json" && mv "$T/m.json" "$FR/.beads/metadata.json"
  fi
  OUT=$(cd "$T" && env -u BEADS_DOLT_AUTO_START -u BEADS_DIR -u BEADS_DB BD_DISABLE_METRICS=1 "$REAL" -C "$FR" list --json 2>&1); RC=$?
  [[ "$RC" -ne 0 ]]; check "$pass: bd exits non-zero" $? "rc=$RC $OUT"
  ! jq -e 'type == "array"' <<<"$OUT" >/dev/null 2>&1; check "$pass: and lists nothing" $? "$OUT"
  [[ ! -e "$FR/.beads/dolt-server.pid" && ! -e "$FR/.beads/dolt" ]]
  check "$pass: and started no server" $? "$(ls -a "$FR/.beads")"
done


echo "== the installed bd is the one this contract was recorded against"
if [[ "$REAL_VERSION" == "$PIN" ]]; then
  pass "bd $REAL_VERSION, as pinned"
elif [[ "${BD_FAKE_ACCEPT_VERSION:-}" == 1 && "$FAIL" == 0 && -n "$REAL_VERSION" ]]; then
  printf '%s\n' "$REAL_VERSION" > "$PIN_FILE"
  pass "re-pinned tests/contract/BD_VERSION from ${PIN:-none} to $REAL_VERSION (BD_FAKE_ACCEPT_VERSION=1, everything else green)"
else
  fail "BD VERSION CHANGED: this contract last passed against bd ${PIN:-none}, and the installed bd is ${REAL_VERSION:-unknown}" \
    "Re-probe whatever the diff above shows, fix bin/bd-fake, then re-run with BD_FAKE_ACCEPT_VERSION=1 to re-pin (only a run with everything else green rewrites it)."
fi

report
