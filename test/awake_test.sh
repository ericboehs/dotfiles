#!/usr/bin/env bash
# Tests for bin/awake's is_running function. Run: test/awake_test.sh
#
# bin/awake is an infinite-loop daemon wrapper with no entry point to call in
# isolation, so this extracts just the is_running function body (between its
# `is_running() {` header and the matching top-level `}`) and sources it,
# instead of running the whole script. Mirrors test/heavy_test.sh.

set -euo pipefail

awake_bin="$(cd "$(dirname "$0")/.." && pwd)/bin/awake"
fn=$(awk '/^is_running\(\) \{/{p=1} p{print} p && /^}/{exit}' "$awake_bin")
[ -n "$fn" ] || { echo "FAIL: could not extract is_running from $awake_bin" >&2; exit 1; }
eval "$fn"

failures=0
assert() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" != "$actual" ]; then
    echo "FAIL: $label: expected [$expected], got [$actual]" >&2
    failures=$((failures + 1))
  fi
}

dir=$(mktemp -d)
other_pid=""
cleanup() {
  if [ -n "$other_pid" ]; then
    kill "$other_pid" >/dev/null 2>&1 || true
  fi
  rm -rf "$dir"
}
trap cleanup EXIT
PIDFILE="$dir/pid"

# No pidfile at all -> not running.
rm -f "$PIDFILE"
is_running && got=true || got=false
assert "no pidfile" false "$got"

# A pidfile pointing at this test's own shell, which really is still alive and
# really does have "awake" in its command line (invoked as .../awake_test.sh
# via the shebang interpreter) -> running. is_running is sourced in-process,
# so $$ here is this script's own pid.
echo $$ > "$PIDFILE"
is_running && got=true || got=false
assert "live pid, awake in command" true "$got"

# A pidfile pointing at a real, live process that is NOT awake (a long-running
# sleep) -> not running. This is the actual bug: a bare `kill -0` would call
# this "running" just because the pid happens to be alive, e.g. because it
# was reused by an unrelated process after awake exited.
sleep 60 &
other_pid=$!
echo "$other_pid" > "$PIDFILE"
is_running && got=true || got=false
assert "live pid, not awake" false "$got"
kill "$other_pid" >/dev/null 2>&1 || true
wait "$other_pid" 2>/dev/null || true
other_pid=""

# A pidfile with a pid that isn't running at all -> not running.
echo 999999 > "$PIDFILE"
is_running && got=true || got=false
assert "dead pid" false "$got"

if [ "$failures" -gt 0 ]; then
  echo "FAILED: $failures assertion(s)" >&2
  exit 1
fi
echo "OK: all awake is_running assertions passed"
