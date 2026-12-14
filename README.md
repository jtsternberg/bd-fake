# bd-fake

A drop-in fake [`bd`](https://github.com/gastownhall/beads) (Beads) for test suites. Scripts that shell out to `bd` hundreds of times run in seconds instead of minutes: a real `bd` call opens a Dolt database (100–500 ms each), and bd-fake answers from one JSON file per root (about 40 ms, most of it Python starting).

It implements only the verbs and flags below, with the `--json` shapes bd 1.3.0 prints. Anything else exits **64** with the argv on stderr, so a new use fails loudly instead of faking a pass. A contract test keeps it honest against a real bd (see [Drift protection](#drift-protection)).

Requires `python3` (3.7+) at runtime. Stdlib only. macOS 12+ or Linux with coreutils 8.30+: the `#!/usr/bin/env -S python3 -I -S` shebang needs an `env` that takes `-S`. With no `python3` on PATH every call exits **127** (env's "command not found").

## Install

```sh
npm install -g github:jtsternberg/bd-fake#v0.2.4   # or: npm install -D github:jtsternberg/bd-fake#v0.2.4
```

Composer installs from the same tag once the repo is listed as a `vcs` repository in your `composer.json`; then `composer require --dev jtsternberg/bd-fake:v0.2.4`. The package is on neither the npm registry nor Packagist, by choice: GitHub is the only distribution until a consumer needs a registry.

Pin a tag: a bare `github:jtsternberg/bd-fake` installs whatever `main` is. Either installer puts a `bd-fake` command in `node_modules/.bin/` or `vendor/bin/`.

## Use it as `bd` in a harness

The command is named `bd-fake`, never `bd`: a `bd` in `node_modules/.bin` or `vendor/bin` would shadow the real one for everything else on that PATH. A harness aliases it for its own processes only, with a temp bin dir first on PATH:

```sh
BIN=$(mktemp -d)
ln -s "$(command -v bd-fake)" "$BIN/bd"          # a symlink: no extra process per call
# or a one-line shim, when the harness needs to set something per call:
#   printf '#!/bin/sh\nexec bd-fake "$@"\n' > "$BIN/bd" && chmod +x "$BIN/bd"
export PATH="$BIN:$PATH"

root=$(mktemp -d)
(cd "$root" && bd init --prefix test --quiet)
id=$(bd -C "$root" create --silent --title "first" --labels a,b)
bd -C "$root" show "$id" --json
```

Composer's `vendor/bin/bd-fake` is a shell proxy, so symlink `vendor/jtsternberg/bd-fake/bin/bd-fake` instead to keep the per-call cost down.

## Environment

| Variable | Effect |
|---|---|
| `BD_FAKE_ALLOWED_ROOTS` | Colon-separated prefixes a root (`-C <dir>`, or the cwd) must resolve under. Default: `$TMPDIR`, `/tmp`, and on macOS the per-user temp dir `mktemp` falls back to. Anything else exits **97**, so a test can never write into a real checkout. |
| `BD_FAKE_LOG` | When set, each call appends exactly one JSON line as it exits: `{"cwd": ..., "argv": [...], "exit": N}`, plus `"error"` on a refused (97) or unsupported (64) call. Tests assert exact command shape with it. |
| `BD_FAKE_REFUSAL_LOG` | When set, each refused or unsupported call appends one text line here. A harness that fails a test on a non-empty file catches the call even when the caller swallowed the exit code. |
| `BD_AUDIT_ENABLED` | As in bd: `audit record` is refused without it. |
| `BD_FAKE_NOW` | Fake-only, not a bd variable. A fixed clock, `YYYY-MM-DDTHH:MM:SSZ` (nothing else: no fraction, no offset): every timestamp a call writes (`created_at`, `updated_at`, `closed_at`, `started_at`, comments, links) is this instead of the time, and so is `audit record`'s (with six zero decimals, the shape bd writes). How a test gives `count`'s date filters issues of different ages: `BD_FAKE_NOW=2026-03-10T12:00:00Z bd create …`, then `close` at another value. `list`, `gate list` and `ready` order by `created_at`, as bd does, so a stamp older than an earlier issue's sorts older. A malformed value exits **64**, writing nothing. Empty is unset. |
| `BD_FAKE_COMMITS` | Fake-only, not a bd variable. The commit count `init` starts a new store at, for `flatten` (default 1; a whole number, 1 or more, else **64**). See [`flatten`](#export-and-flatten). |
| `BD_FAKE_SEAMS` | Faults and a fake clock for the code under test: see [Seams](#seams). |
| `BD_FAKE_REAL_BD` | For `--check-schema`: the real bd to read `bd schema` from, instead of the first `bd` on PATH that is not bd-fake. |

## Seams

`BD_FAKE_SEAMS` makes chosen calls slow, hang, fail, answer from the test, or move a fake clock, so a suite can test its timeouts and retries against bd-fake instead of a hand-rolled stub that accepts any flag. One rule per line:

```
MATCHER => [on RANGE] ACTION
```

**Matcher**: the verb (`list`, `gate create`) optionally followed by a pattern for the rest of the call, which is its arguments with `-C <dir>` and `--readonly` removed, joined by single spaces. `*` matches anything; everything else is literal. Matching is on the text, so it depends on word order: `show --json` fires on `show --json x-1` but not on `show x-1 --json`; write `show *--json` to match both. `list` matches every `list`; `list *--limit 1` only a `list` that ends in `--limit 1`; `*` every call. `version` never matches: it reads no store.

**`on RANGE`** limits a rule to the matcher's Nth calls, counted per matcher text, per root, in `<root>/.bd-fake.seams.json` (delete it to start over): `on 1`, `on 2-3`, `on 2-` (from the second), `on -2` (the first two). Several rules with the same matcher make a sequence.

| Action | Effect |
|---|---|
| `fail RC [TEXT]` | Exit `RC` (1–255), `TEXT` on stderr, nothing on stdout. `on 1 fail 1 …` is fail-once. |
| `sleep SECONDS` / `sleep forever` | Wait, then go on (`SECONDS` up to 1e9). `forever` is a hang for a timeout to kill. |
| `reply TEXT` | Print `TEXT` and exit 0, in place of the verb: a canned answer, or one step of a sequence. |
| `clock FILE STEP` | Add `STEP` seconds (may be fractional or negative) to the number in `FILE` (absent is 0) and go on. The test reads `FILE`, or points the code under test's clock seam at it. Parallel calls each add once, even from several roots sharing one `FILE` (it is locked by `FILE.lock` beside it); a failed or hung call has already added its step. |
| `run COMMAND` | Run `/bin/sh -c 'COMMAND "$@"'` with the call's arguments, in place of the verb; its stdout, stderr and exit code are the call's, and `BD_FAKE_ROOT` names the root. This is the way to answer a verb bd-fake does not implement (`gc`) or to do a side effect. |

Every matching rule fires: sleeps and clocks first, then the first `fail`, `reply` or `run` ends the call.

Strictness stays. A call bd-fake refuses (64) is still refused, and no seam but `run` can answer it; `run` answers a refused call only when the verb is one bd-fake has no notion of (`gc`) and the matcher, with no `*`, is the whole call: `gc --skip-decay --force => run ./fake-gc` leaves `gc --other` refused, and no `run` rule rescues `show --limit 1` or `list --limt 5`. Every refusal, 64 and 97, is checked before any seam applies and logged to `BD_FAKE_REFUSAL_LOG`, so a `reply`, `fail` or `sleep` never pre-empts `show` without `--json`, `list` with arguments, a directory with no store, `init` over a real bd store, and the like. A malformed rule exits 64 and is logged to `BD_FAKE_REFUSAL_LOG`: so does one that can never fire, meaning a first word that is no verb bd-fake has (`lsit`; `*` and patterns like `li*` pass), a subverb it has not (`gate creat`), a `--flag` it refuses for that verb (`show --limit`; only flags before the first positional word are checked, and the word after a flag that takes a value is its value, so `note x use --force` and `create --title --weird` pass), or a `run` rule on a verb it has not with a `*` in it (`gc* => run …`; `gc --force => run …` is the whole call, so `gc` alone matches only a bare `bd gc`), a `sleep` that is negative, not finite or above 1e9 (say `forever`), a `clock` step or file that is not a finite number or cannot be written, and a corrupt `.bd-fake.seams.json`. A `reply` is not checked against bd's shape; the fixtures in the store are.

```sh
# a hang for a timeout test, then fail-once, then a clock that ticks 5 s a call
BD_FAKE_SEAMS=$'list --json => on 1 sleep forever\nshow * => on 1 fail 1 database is locked\n* => clock /tmp/clock 5' bd -C "$root" list --json
```

## `--readonly` and `count`

`--readonly` is bd's global flag, valid wherever `-C` is (before the verb, after it, `--readonly=false`; the last one wins; Go's `ParseBool` spellings, anything else exits 1). Read-only mode is also on when `BD_READONLY` is in the environment or `readonly: true` is in the root's `.beads/config.yaml`, ranked flag, then env, then file. An explicit flag wins either way (`BD_READONLY=1 bd --readonly=false create` writes). A set `BD_READONLY` ends the search: a value `ParseBool` refuses (`yes`, `maybe`) is off, with no error, and the file is not consulted; an empty one is unset. The file's value is read as YAML would (`1`, `t`, `"true"`, `True` are on; `yes` is off), the key in any case; only a top-level line is read. Reads pass. A write (`create`, `update`, `close`, `delete`, `note`, `comments add`, `gate create`, `gate resolve`, `dep add`, `dep remove`, and `flatten` without `--dry-run`) exits **1** with `Error: operation '<verb>' is not allowed in read-only mode` on stderr (`comments add` is `comment add`), nothing on stdout even under `--json`, and nothing written. bd checks it before anything else about the call, so `update <id>` with nothing to update and `delete <id>` without `--force` are refused too. `init`, `audit record`, `export` (even with `-o`) and `flatten --dry-run` are not blocked by bd, nor by the fake. The refusal is bd's own error: a seam may answer it, but a root with no store is still **97** first.

`count` counts every issue in the store, closed and gates included (it has no default filter, unlike `list`). Plain: `{"count": N, "schema_version": 1}`. With one `--by-*` flag: `{"groups": [{"count": N, "group": G}, ...], "schema_version": 1, "total": N}`, groups sorted by name, `total` the matching issues (not the sum of the groups, since `--by-label` counts an issue under each label), `[]` when nothing matches. `--by-priority` names groups `P0`..`P4`; `--by-label` puts unlabeled issues under `(no labels)`. `--label` repeats or comma-separates and is AND; an empty `--status` or `--type` is no filter. Only `--json` is supported.

`--created-after`, `--created-before`, `--closed-after` and `--closed-before` take a date and are ANDed with every other filter and with `--by-*`. Both ends are strict (`after` is `>`, `before` is `<`: an issue stamped exactly at the bound is out), compared in whole seconds with a fraction on the bound dropped, as bd does. `--closed-*` matches only issues that have a `closed_at`, so an open or reopened one never does. A repeated flag keeps the last; an empty value is no filter; a flag with no value exits 1. A value is **`YYYY-MM-DD`**, read as midnight in the caller's local time zone (`TZ`), or **RFC3339** (`2026-03-11T12:00:00Z`, `…-05:00`, `…+00:00`, `.5` fractions; `T` and `Z` upper case, as Go reads them). Anything else exits **64**, including values bd takes: its parser also reads `+6h`, `tomorrow`, `2026-03-11T12:00:00` and `2026-03-11 12:00:00` (local time), and natural language. `--updated-after` and `--updated-before` stay refused.

## `export` and `flatten`

`export` writes one JSON line per issue in the store, closed and gates included, so the line count is what `count` says. A line is bd's record: `_type: "issue"` first, then the fields `list` prints (with every dependency link, but no `parent`), then `comments` when there are any, then `dependency_count`, `dependent_count` and `comment_count`; compact, with `<`, `>` and `&` escaped as Go does. Order is `list`'s. Without `-o` (or with `-o ''`) the lines go to stdout. With `-o FILE` / `--output FILE` they go to a temp file beside it, renamed over it, mode 0644, and `Exported N issues to FILE` goes to **stderr**, stdout staying empty, `--json` or not. A relative `FILE` is the caller's cwd's, not `-C`'s, as in bd. An `-o` whose directory exists outside `BD_FAKE_ALLOWED_ROOTS` is refused (97). A directory that does not exist is bd's exit 1, `failed to create output file: atomicfile: create temp: open DIR/.~NAME.DIGITS: no such file or directory`, as a JSON error on stdout under `--json`.

`flatten` reads and resets a commit counter the fake keeps in the store (`commits` in `.bd-fake.json`). It starts at 1 at `init` (or at `BD_FAKE_COMMITS`), and each call that writes the store adds 1; a read, or a write that changed nothing, adds none. Real bd's count is arbitrary: a fresh embedded `bd init` is already at 76, so a test reads the count from `flatten --dry-run --json` instead of assuming a number. `--force` leaves 2, which is what bd's log shows after a flatten (dolt's root commit and the squash), though its reply says `commits_after: 1`. To start a store at a chosen count, init it with `BD_FAKE_COMMITS=N`, or rewrite `commits` in the store.

- `--dry-run [--json]`: `{commit_count, dry_run: true, initial_hash, remote_refs: null, schema_version, size_before_bytes, tags: null, would_flatten}`, or the `DRY RUN — Flatten preview` text. It is a read: `--readonly` passes, and it wins over `--force`. `initial_hash` is the constant `bdfake` + 26 zeros.
- `--force` / `-f [--json]`: `{commits_after: 1, commits_before, elapsed_ms, freed_bytes, gc_mode: "full", remote_refs_pruned: null, schema_version, size_after_bytes, size_before_bytes, success: true, tags_anchoring: null}`, or bd's `Flattening N commits...` text. Read-only mode refuses it as any write.
- Neither flag: exit 1, `Error: would squash N commits into 1 (irreversible)` then `Hint: Use --force to confirm or --dry-run to preview.` on stderr; under `--json`, `{error, hint, schema_version}` on stdout.
- A store at 1 commit: the dry run says `would_flatten: false` and `Already flat (1 commit). Nothing to do.`; `--force` or neither flag exits 0 with `{commit_count: 1, message: "already flat", schema_version, success: true}`. That is bd's source (`cmd/bd/flatten.go`), not a probe: no bd store is ever at one commit, so it is not contracted.
- Sizes and `elapsed_ms` are always 0 (`Store: 0 B → 0 B (freed 0 B)`, `Time: 0s`): fake-only values. A store init'ed with `--server` leaves the size fields and the `Store:` line out, as bd does against a server, which it cannot measure.

## Exit codes

`0` success, `1` what bd itself would refuse (missing id, cycle, closing a blocked issue, …), **`64`** a verb or flag bd-fake does not implement, **`97`** a root outside `BD_FAKE_ALLOWED_ROOTS`, a directory with no store, or `init` over a real bd store, `141` broken pipe.

## What it implements

Every flag below is accepted. **Contracted** means `tests/contract_test.sh` makes that call against a real bd 1.3.0 and requires the same exit code and, for JSON, the same output once ids and timestamps are normalized. Text output is compared only where the table says so; elsewhere it is close to bd's but not checked.

Every call may carry `-C <dir>`, `--directory <dir>` or `--directory=<dir>` (all contracted), and `--readonly` (see below). `--db` and `--global` are refused (97): both name a store around the root the fence checks.

| Verb | Contracted | Accepted, not contracted |
|---|---|---|
| `init` | `--non-interactive --init-if-missing --skip-agents --skip-hooks --prefix --server --external --server-host --server-port --server-user --database` (exit code; the server flags are accepted and ignored) | `--quiet` |
| `info` | text: has a `Database:` line. `--json`: its keys, `issue_count`, `schema_version` and `config`; `database_path` and `mode` are strings, but the fake's own (its JSON file, `"fake"`) | |
| `version`, `--version` | | Answers from any directory, fenced or not. `--bd-fake-version` prints bd-fake's own version (`bd-fake 0.2.4`). |
| `create` | `--silent --json --no-inherit-labels --type --priority --title --description --parent --status --labels --metadata --deps`; `--json` wins over `--silent` | `--metadata @file`, `--deps blocks:<id>` (exit 64) |
| `show <id>...` | `--json`, found, missing, and both | text (exit 64) |
| `list` | `--json --all --label --metadata-field --parent --type`, `--limit 0` and `--limit N`; no 50-row default when stdout is not a terminal. Order: priority, then newest `created_at`, then id | the 50-row default on a terminal; text (exit 64) |
| `update <id>...` | `--json --force --set-metadata --unset-metadata --append-notes --status --add-label --remove-label --set-labels`, several ids with some refused; `started_at` stamped on the first move to `in_progress` | |
| `close <id>...` | `--json --force --reason`, several ids with some refused or missing | |
| `delete <id>...` | without `--force` (exit code, and that nothing is deleted; the preview text is not compared); `--force`; `--force --json` with one id | `--json` without `--force`, `--json` with several ids (exit 64: bd counts the events it drops, which the fake does not keep) |
| `note <id> <text>` | `--json` | |
| `comments <id>` | `--json`; text: says `No comments`, or carries the comment | |
| `comments add <id> <text>` | `--json` | |
| `gate create` | `--type --blocks --await-id --reason --json`; text: the first line | |
| `gate resolve <id>` | `--reason`, `--json` (bd prints text for it, and so does the fake) | |
| `gate list` | `--json`. Order: newest `created_at`, then id | text (exit 64) |
| `dep add <a> <b>` | `--json --type`, and bd's refusals (missing id, self, cycle, parent, child, a link of another type) | |
| `dep remove <a> <b>` | `--json`, nothing to remove, missing id | |
| `ready` | `--json --parent --label`, `--limit N`. Order: priority, then oldest `created_at`, then id | text (exit 64) |
| `count` | `--json --label --status --type --by-status --by-priority --by-type --by-label --created-after --created-before --closed-after --closed-before`: the plain `{count}` and grouped `{groups, total}` shapes, `--readonly`, and two `--by-*` flags (exit 1, JSON error on stdout); dates as `YYYY-MM-DD` or RFC3339, strict bounds, a bare date in the local zone | text, a date in any other form, and every other flag of bd's (`--assignee`, `--priority`, `--updated-*`, …) or a positional: exit 64 |
| `audit record` | `--kind --issue-id --response --tool-name`, with and without `BD_AUDIT_ENABLED` | |
| `export` | `-o --output --json`: every record, ids and timestamps normalized; to stdout and to a file; the stderr summary; a line count equal to `count`; a relative path; `-o ''`; an unwritable path; `-o` with no value; `--readonly` | `-oFILE`, `-o=FILE`, positionals (bd ignores them), and every other flag of bd's (`--all`, `--include-memories`, `--include-infra`, `--scrub`, `--exclude-owner`, `--verbose`): exit 64 |
| `flatten` | `--dry-run --force -f --json`: the keys and value types of both replies (the count before a flatten is bd's own, so only its type), the text with counts, hash, sizes and time masked, neither flag (exit 1, hint), `--force=false`, `--dry-run --force`, `--readonly`, and exactly 2 commits after a flatten and 3 after one more `create` | a store at 1 commit (bd's source, see above); positionals (bd ignores them): exit 64 |

Under `--json`, `close`, `note`, `comments add`, `dep add`, `dep remove`, `gate create`, `export` and `flatten` print a refusal as `{"error": ..., "schema_version": 1}` on stdout, as bd does; `update --json` puts its error object on stderr. Both are contracted.

The store is `<root>/.bd-fake.json`, locked with `flock` on `<root>/.bd-fake.lock`, so parallel writers do not lose each other's writes. `init` also writes `.beads/metadata.json` and `.beads/dolt-server.port` naming port 1, and `dolt.auto-start: false` in `.beads/config.yaml`: a real bd that ends up pointed at a fake root gets "connection refused" instead of falling back to the caller's database (gastownhall/beads#5756) or starting a server.

## Changes

- **0.2.4**: `export` (`-o`/`--output`, or stdout) and `flatten` (`--dry-run`, `--force`/`-f`, `--json`), with a per-store commit counter and `BD_FAKE_COMMITS` to start it.
- **0.2.3**: works on Python 3.15, whose JSON scanner needs `array_hook`; a newer one that refuses the settings falls back to `json`. Tests run on macOS's `/bin/bash` 3.2 and without GNU `timeout`.
- **0.2.2**: `count --created-after --created-before --closed-after --closed-before`, and `BD_FAKE_NOW` to stamp issues with chosen times. `list`, `ready` and `gate list` order by `created_at` then id, as bd does (they ordered by insertion).
- **0.2.1**: the `--readonly` global flag, read-only mode from `BD_READONLY` and `.beads/config.yaml`, and `count`.
- **0.2.0**: `BD_FAKE_SEAMS` (above) and `list --type`.

## Known gaps

Differences from bd 1.3.0 left alone, found by review and not worth the code:

- A flag value that reads `--readonly`: the fake strips it wherever it sits, bd takes it as the value. `create --silent --title --readonly` makes an issue titled `--readonly` in bd; the fake exits 1 with `flag needs an argument: --title`, and that call is not logged as a refusal. `-C` may have the same flaw (untested).
- Malformed writes under `--readonly`, `BD_READONLY` or the config key differ from bd in stderr only (both exit 1 and write nothing). `delete` with no id: bd prints the read-only line, the fake `delete needs an issue id`. bd does not check read-only first for every verb either: `update`, `create` and `dep add` print their arity error first.
- A `config.yaml` bd cannot parse is ignored by bd, so its `readonly:` line is too; the fake reads line by line and would still honor it.
- Duplicate `readonly:` keys: bd cannot parse the file and ignores it, so a write goes through; the fake takes the last key (`false` then `true` refuses the write).
- An indented `readonly:` is ignored by the fake. bd reads it as top-level when it is the only entry in the file, as it is in a freshly initialised `config.yaml`, which is all comments.
- The `readonly:` value in `config.yaml` is an allowlist. On: `1 t T TRUE true True`. Off: `0 f F FALSE false False` and the strings bd was shown to allow a write for (`maybe yes Yes no n off on y null Null NULL ~ [true] true#c`, quoted `""` and `"2"`). Anything else exits 64 on every call, reads included, and is logged as unsupported: an empty value (a bare `readonly:` is null in bd, and `readonly:` with the value on the next line is its value), any other number (bd reads nonzero ones as on, `.inf` and `.nan` too, and `0.0` `00` `-0` as off), a tag, anchor, alias, block scalar, any other string, and a double-quoted value with an escape (`"\x31"` is on in bd).
- A `readonly:` the fake does not see at all, and so lets a write through where bd refuses: a flow mapping (`{readonly: true}`), a complex key (`? readonly` then `: true`), a tagged key (`!!str readonly: true`). A plain value continued on the next indented line (`readonly: t` then `  rue`) is read by the fake as its first line only; bd joins the lines.

- A date `count` refuses (64) that bd answers or rejects, and what bd says to a value it rejects: exit 1, `{"error": "parsing --created-after: cannot parse time expression: \"nonsense\" (examples: +6h, tomorrow, 2025-01-15)", "schema_version": 1}` on stdout, nothing on stderr. The fake does not tell bd's natural-language layer's hits from its misses (`2026-13-01` and `12/11/2026` are dates to bd, `20261212` and `2026-12` are not), so it refuses both and no bad-date case is contracted. With two `--by-*` flags and a bad date, bd gives the `--by-*` error (exit 1) and the fake refuses the date (64).
- An RFC3339 `count` bound whose UTC instant is outside years 0000-9999 (`9999-12-31T23:59:59-23:59`, `0000-01-01T00:00:00+01:00`): bd exits 1 with dolt's `Incorrect datetime value`, the fake exits 64. Not contracted. A bare date in that range is answered by bd in any zone; the fake answers it too, except `0000-01-01`, which it refuses (64) because the C library has no year 0.
- A bare date at a local midnight a zone skips (a spring-forward gap at 00:00): the fake takes the C library's answer, bd Go's.
- A store's `created_at` or `closed_at` that is not RFC3339 (a hand-edited one) exits 64 when a date filter reads it.

- `export` leaves out what bd does by default and the fake never has: wisps (`--ephemeral`), templates, and the infrastructure types (agents, roles, messages). The fake's `create --type agent` makes an issue `export` writes and bd's would not. Memories (`bd remember`) are left out by bd too, without `--include-memories` or `--all`, which the fake refuses.
- An `export -o` whose rename fails after the temp file is written (`FILE` is a directory) exits 1 with `failed to finalize export file: …`, worded by the fake, not probed.
- The `flatten` commit counter moves once per call that writes; bd 1.3.0's count after `init` is 76 (embedded), not 1. A create after a flatten is one commit in both, contracted.

## Drift protection

- **Contract test** (`tests/contract_test.sh`): one fixed script of calls, the **Contracted** column above, played against bd-fake and a real bd on a throwaway dolt server. Exit codes and JSON, with ids and timestamps normalized, must match.
- **Version pin** (`tests/contract/BD_VERSION`): the bd the contract last passed against. Any other installed version fails the contract loudly, even when every step matches. After re-probing and fixing the fake, `BD_FAKE_ACCEPT_VERSION=1 bash tests/contract_test.sh` rewrites the pin, and only on a run where everything else is green.
- **Schema check** (`bd-fake --check-schema`): validates the fake's show, list, ready, gate and comment records against a real bd's `bd schema`. A keyword it does not implement, a `format` other than `date-time`, or tuple-form `items` fails the check instead of passing unchecked. With no real bd on PATH it prints a skip and exits 0.

## Tests

```sh
bash tests/run.sh
```

Runs `fake_test.sh` and `schema_test.sh` always, and `contract_test.sh` (about a minute) when a real `bd` and `dolt` are on PATH; it says so when it skips. `BD_FAKE_REQUIRE_CONTRACT=1` turns that skip into a failure. CI sets it, and installs bd at `tests/contract/BD_VERSION` and dolt at `tests/contract/DOLT_VERSION` from their release tarballs on Ubuntu and macOS, each checked against a sha256 first (bd's from the release's `checksums.txt`, dolt's pinned in the workflow).

## License

MIT
