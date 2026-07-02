#!/usr/bin/env bash
# End-to-end smoke test for the tix CLI.
#
# The zig test suite covers the store library; this exercises the actual
# binary: exit codes, table output, JSON validity, and argument validation.
#
# Usage: ./scripts/cli-smoke.sh [path-to-tix-binary]
set -u

TIX="${1:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/tix}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/tix-cli-smoke.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
check() { # check <desc> <expected-exit> <cmd...>
    local desc="$1" want="$2"
    shift 2
    "$@" >"$WORK/out" 2>"$WORK/err"
    local got=$?
    if [ "$got" -ne "$want" ]; then
        echo "FAIL: $desc (exit $got, want $want)"
        sed 's/^/      /' "$WORK/err"
        FAILURES=$((FAILURES + 1))
    else
        echo "ok:   $desc"
    fi
}
check_out() { # check_out <desc> <pattern>
    local desc="$1" pattern="$2"
    if grep -q "$pattern" "$WORK/out"; then
        echo "ok:   $desc"
    else
        echo "FAIL: $desc (output missing: $pattern)"
        sed 's/^/      /' "$WORK/out"
        FAILURES=$((FAILURES + 1))
    fi
}
check_json() { # check_json <desc>  -- validates $WORK/out is parseable JSON
    local desc="$1"
    if python3 -c 'import json,sys; json.load(sys.stdin)' <"$WORK/out" 2>/dev/null; then
        echo "ok:   $desc"
    else
        echo "FAIL: $desc (invalid JSON)"
        sed 's/^/      /' "$WORK/out"
        FAILURES=$((FAILURES + 1))
    fi
}

[ -x "$TIX" ] || { echo "tix binary not found at $TIX (run 'zig build' first)"; exit 2; }
cd "$WORK"

# ─── init / store discovery ─────────────────────────────────────────────────
check "no store yet: list fails" 1 "$TIX" list
check "init" 0 "$TIX" init --prefix smoke
check "init is idempotent" 0 "$TIX" init --prefix smoke

# ─── add ────────────────────────────────────────────────────────────────────
check "add" 0 "$TIX" add "First issue" -p 1 -a alice -t bug
ID1="$(cat "$WORK/out")"
check "add -q returns bare id" 0 "$TIX" add "Second issue" -p 3 -q
ID2="$(cat "$WORK/out")"
case "$ID1" in smoke-*) echo "ok:   id has prefix" ;; *) echo "FAIL: id prefix ($ID1)"; FAILURES=$((FAILURES + 1)) ;; esac
check "add without title fails" 1 "$TIX" add -p 2
check "add rejects priority 0" 1 "$TIX" add "bad pri" -p 0
check "add rejects priority 6" 1 "$TIX" add "bad pri" -p 6
check "add rejects non-numeric priority" 1 "$TIX" add "bad pri" -p high

# ─── list / ready / show ────────────────────────────────────────────────────
check "list" 0 "$TIX" list
check_out "list shows plain priority" "^${ID1}  *open  *1  *alice"
check "ready" 0 "$TIX" ready
check_out "ready shows both issues" "$ID2"
check "list --json" 0 "$TIX" list --json
check_json "list --json is valid JSON"
check "show" 0 "$TIX" show "$ID1"
check_out "show has title" "Title: First issue"
check "show unknown id fails" 1 "$TIX" show smoke-zzzzzz

# ─── status validation ──────────────────────────────────────────────────────
check "status in_progress" 0 "$TIX" status "$ID1" in_progress
check "status rejects typo" 1 "$TIX" status "$ID1" closd
check "edit --status rejects typo" 1 "$TIX" edit "$ID1" --status done
check "edit --priority rejects 99" 1 "$TIX" edit "$ID1" --priority 99
check "status closed" 0 "$TIX" status "$ID1" closed
check "closed issue leaves ready" 0 "$TIX" ready
if grep -q "$ID1" "$WORK/out"; then
    echo "FAIL: closed issue still in ready"
    FAILURES=$((FAILURES + 1))
else
    echo "ok:   closed issue not in ready"
fi

# ─── deps drive ready ───────────────────────────────────────────────────────
check "add blocker" 0 "$TIX" add "Blocker" -p 2 -q
ID3="$(cat "$WORK/out")"
check "dep add blocks" 0 "$TIX" dep add "$ID3" blocks "$ID2"
check "ready hides blocked issue" 0 "$TIX" ready
if grep -q "$ID2" "$WORK/out"; then
    echo "FAIL: blocked issue still ready"
    FAILURES=$((FAILURES + 1))
else
    echo "ok:   blocked issue hidden from ready"
fi
check "dep rejects bad kind" 1 "$TIX" dep add "$ID3" needs "$ID2"
check "dep rejects self-dependency" 1 "$TIX" dep add "$ID3" blocks "$ID3"

# ─── comments & search ──────────────────────────────────────────────────────
check "comment" 0 "$TIX" comment "$ID2" -m "some xylophone detail" --author bob
check "search finds comment text" 0 "$TIX" search xylophone
check_out "search hit" "$ID2"
check "search --json" 0 "$TIX" search xylophone --json
check_json "search --json is valid JSON"

# ─── JSON escaping of user input ────────────────────────────────────────────
check "add with quote in assignee" 0 "$TIX" add "Escape test" -a 'ali"ce' -q
check "list --json with hostile assignee" 0 "$TIX" list --json
check_json "list --json survives quotes in assignee"
"$TIX" add 'Title with "quotes" and \backslash' -q >"$WORK/id4"
"$TIX" show "$(cat "$WORK/id4")" --json >"$WORK/out" 2>/dev/null
check_json "show --json survives quotes in title"

# ─── unknown command ────────────────────────────────────────────────────────
check "unknown command fails" 1 "$TIX" frobnicate

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "all CLI smoke checks passed"
else
    echo "$FAILURES CLI smoke check(s) FAILED"
    exit 1
fi
