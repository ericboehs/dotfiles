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

# A pidfile pointing at this test's own shell -> not running: the command
# line is .../test/awake_test.sh (invoked via the shebang interpreter), which
# only shares a substring with "awake", not the actual script. This used to
# assert true here, exercising the same `grep -q awake` bug this file now
# guards against (see the ps-stub cases below). is_running is sourced
# in-process, so $$ here is this script's own pid.
echo $$ > "$PIDFILE"
is_running && got=true || got=false
assert "live pid, name merely contains awake (awake_test.sh)" false "$got"

# ps-stub cases: is_running shells out to `ps`, and a shell function named ps
# takes precedence over the real binary, so these pin down exactly what
# command lines are (and are not) recognized without needing to spawn a real
# bash-invoked bin/awake or a real vim. $$ (this test's own pid) is always
# alive, so kill -0 passes regardless of what `ps` is stubbed to return.
echo $$ > "$PIDFILE"

ps() { echo "/bin/bash /Users/x/dotfiles/bin/awake"; }
is_running && got=true || got=false
assert "bash-invoked bin/awake, no args (monitor mode)" true "$got"

ps() { echo "/bin/bash /Users/x/dotfiles/bin/awake on"; }
is_running && got=true || got=false
assert "bash-invoked bin/awake, with a command arg" true "$got"

# A flag between the interpreter and the script (e.g. `bash -x bin/awake`)
# used to be mistaken for the script name itself; it must still count as running.
ps() { echo "/bin/bash -x /Users/x/dotfiles/bin/awake"; }
is_running && got=true || got=false
assert "bash -x bin/awake (interpreter flag)" true "$got"

# A space in bin/awake's own path used to split across `parts`, landing "awake"
# in an arg slot instead of prog/arg and reporting "not running". A spaced
# path only counts when it names a real file, so make one.
mkdir -p "$dir/eric boehs/bin"
: > "$dir/eric boehs/bin/awake"
ps() { echo "/bin/bash $dir/eric boehs/bin/awake"; }
is_running && got=true || got=false
assert "bash-invoked bin/awake, path contains a space" true "$got"

ps() { echo "/bin/bash $dir/eric boehs/bin/awake on"; }
is_running && got=true || got=false
assert "bash-invoked bin/awake, path contains a space, with a command arg" true "$got"

ps() { echo "/bin/bash /Users/x/dotfiles/bin/awake --force"; }
is_running && got=true || got=false
assert "bash-invoked bin/awake --force" true "$got"

# `-c` makes the rest a command string, not a script path.
ps() { echo "bash -c vim bin/awake"; }
is_running && got=true || got=false
assert "bash -c 'vim bin/awake' is not awake running" false "$got"

ps() { echo "/bin/zsh -lc /Users/x/dotfiles/bin/awake"; }
is_running && got=true || got=false
assert "zsh -lc (bundled -c) is not awake running" false "$got"

# awake as an argument to some other script is not awake itself.
ps() { echo "zsh run.sh x/bin/awake"; }
is_running && got=true || got=false
assert "zsh run.sh x/bin/awake is not awake running" false "$got"

ps() { echo "/bin/bash /Users/x/dotfiles/bin/awake extra"; }
is_running && got=true || got=false
assert "bin/awake followed by a non-awake argument" false "$got"

# The actual bug: a plain substring grep would call this "running" too, just
# because "awake" appears somewhere on the command line of an unrelated
# process editing the file.
ps() { echo "vim bin/awake"; }
is_running && got=true || got=false
assert "vim editing bin/awake is not awake running" false "$got"

unset -f ps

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
