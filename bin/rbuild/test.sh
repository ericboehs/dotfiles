#!/bin/bash
# These are deliberate test patterns, so they're disabled for the whole file:
#   SC1091  sources the scripts under test by a path built from $here; shell-lint checks them itself
#   SC2030/SC2031  each case exports its stubs (HOME, PATH, ...) inside a ( ) subshell on purpose,
#           so nothing leaks into the next case
#   SC2015  `check && pass || fail`: pass only prints, so fail never runs after a pass
#   SC2016  printf/sh -c strings carry a literal $ for the stub or the shell under test to expand
# shellcheck disable=SC1091,SC2015,SC2016,SC2030,SC2031
# Lightweight, network-free regression tests for the P1s found in the nightly review of
# bin/rcargo, bin/rtest and bin/rbuild/remote.sh:
#   1. an argument containing ' and $(...) must survive two nested shells (ssh's login shell,
#      then $SHELL -lc) intact, with nothing extra executed.
#   2. Ctrl-C/TERM during a held slot must exit 130/143, not fall through to more work.
#   3. two concurrent take_slot callers must never both hold the same lock dir.
#   4. bin/rtest: a normal remote test failure (nonzero rc, a real summary) must reach the
#      failed-class rerun, not read as a broken run and bail with exit 75.
#   5. bin/rtest: an absolute $root/bin/test must still reach the remote host as the relative
#      "bin/test", not as a local path that doesn't exist there (or resolves to another checkout).
#   6. a dead-pid stale lock being reaped by two racers must still never give both a slot.
#   7. bin/rtest: a failed test file path with a space in it must survive the local rerun and the
#      cargo/local split as one argument, not word-split into two nonexistent paths.
# None of this touches a real host or the real $LOCKS cache (every test overrides LOCKS to a
# throwaway tmp dir after sourcing remote.sh, which hardcodes it on source). Tests 4+ that exercise
# bin/rtest itself also override HOME to a throwaway dir (remote.sh picks $LOCKS from $HOME on
# source) and stub ssh/rsync on PATH, so nothing reaches a real host either.
set -uo pipefail

here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
# shellcheck source=bin/rbuild/remote.sh
source "$here/remote.sh"
sh_under_test=${RBUILD_TEST_BASH:-bash}

fails=0
pass() { printf '  ok   - %s\n' "$1"; }
fail() { printf '  FAIL - %s\n' "$1"; fails=$((fails + 1)); }

tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- 1. quoting survives two shell levels -----------------------------------------------------
test_quoting() {
  local work="$tmp/quoting" injected out err cmd
  mkdir -p "$work"
  cat > "$work/cargo" <<'SH'
#!/bin/bash
printf 'ARG:%s\n' "$@"
SH
  chmod +x "$work/cargo"
  # Fakes the remote `$SHELL -lc CMD`: a second, real shell parses CMD. This is "the inner shell"
  # from the finding; ssh's own login shell (layer 1, simulated by the `bash -c "$cmd"` below) is
  # what hands CMD to it.
  cat > "$work/shell_stub" <<'SH'
#!/bin/bash
shift
eval "$1"
SH
  chmod +x "$work/shell_stub"

  injected="it's \$(touch $work/PWNED) ; echo pwned"
  cmd="cd /tmp && \$SHELL $(shell_lc nice -n 5 cargo "$injected")"
  out="$work/out"; err="$work/err"
  SHELL="$work/shell_stub" PATH="$work:$PATH" "$sh_under_test" -c "$cmd" >"$out" 2>"$err"

  if [ -e "$work/PWNED" ]; then
    fail "quoting: injected \$(...) executed"
  else
    pass "quoting: \$(...) in an argument did not execute"
  fi
  if grep -qxF "ARG:$injected" "$out"; then
    pass "quoting: argument with ' and \$(...) round-tripped byte-for-byte"
  else
    fail "quoting: argument mangled in transit (got: $(cat "$out"), err: $(cat "$err"))"
  fi
}

# rtest_fixture WORKDIR: a throwaway git worktree plus stub ssh/rsync (both network-free, both
# understand only what sync_to/the remote test run actually send) for driving bin/rtest itself.
# Sets SSH_LOG (every non-trivial remote command bin/rtest sent, one per line) and LOCAL_LOG (every
# local bin/test invocation, one per line) inside WORKDIR for callers to inspect afterward.
rtest_fixture() {
  local work=$1
  mkdir -p "$work/home" "$work/stubs" "$work/repo/test" "$work/repo/bin"
  cat > "$work/stubs/ssh" <<'SH'
#!/bin/bash
# Understands: the reachability probe (last arg "true"), sync_to's one-time remote-rsync-version
# probe (a fake 3.x banner, so it's never mistaken for openrsync), sync_to's remote mkdir (a
# no-op here), and the actual test run (logged, then answered with $REMOTE_OUT/$REMOTE_RC).
args=("$@")
n=${#args[@]}
host=${args[$((n - 2))]}
cmd=${args[$((n - 1))]}
[ "$cmd" = true ] && exit 0
case $cmd in
  *--version) printf 'rsync  version 3.2.7  protocol version 31\n'; exit 0 ;;
  *'mkdir -p "tmp/rcargo/'*) exit 0 ;;
esac
[ -n "${SSH_LOG:-}" ] && printf 'HOST=%s CMD=%s\n' "$host" "$cmd" >> "$SSH_LOG"
printf '%s' "${REMOTE_OUT:-}"
exit "${REMOTE_RC:-0}"
SH
  cat > "$work/stubs/rsync" <<'SH'
#!/bin/bash
# sync_to's rsync_bin check runs "$RSYNC" --version before ever touching real files; answer with
# a 3.x banner so that check passes and the stub (set via RBUILD_RSYNC below) keeps standing in
# for a real rsync instead of this host's own real Homebrew rsync taking over.
[ "${1:-}" = --version ] && { printf 'rsync  version 3.2.7  protocol version 31\n'; exit 0; }
exit 0
SH
  chmod +x "$work/stubs/ssh" "$work/stubs/rsync"
  cat > "$work/repo/bin/test" <<'SH'
#!/bin/bash
# argc logged too, not just $*: $* joins args with a space either way, so it can't tell a single
# "a b" argument from the word-split "a" "b" pair a caller bug would send instead.
[ -n "${LOCAL_LOG:-}" ] && printf 'LOCAL_RUN argc=%d:%s\n' "$#" "$*" >> "$LOCAL_LOG"
printf '%s\n' "${LOCAL_OUT:-0 runs, 0 assertions, 0 failures, 0 errors}"
exit "${LOCAL_RC:-0}"
SH
  chmod +x "$work/repo/bin/test"
  cat > "$work/repo/test/foo_test.rb" <<'RB'
class FooTest < Minitest::Test
end
RB
  (cd "$work/repo" && git init -q && git config user.email t@t.example && git config user.name t)
}

# --- 4. a normal remote test failure reaches the failed-class rerun, not exit 75 ---------------
test_rtest_normal_failure_reruns() {
  local work="$tmp/rtest_failure" rtest="$here/../rtest" out err rc
  rtest_fixture "$work"
  out="$work/out"; err="$work/err"
  (
    cd "$work/repo" || exit 99
    export HOME="$work/home" PATH="$work/stubs:$PATH" RBUILD_RSYNC="$work/stubs/rsync"
    export RBUILD_REMOTE_ONLY=1 RTEST_HOST=gfew
    export SSH_LOG="$work/ssh.log" LOCAL_LOG="$work/local.log" LOCAL_RC=0
    # rc 1 with a real "N runs..." summary (N > 0): botsun's bin/test exits 1 on any failing
    # test, same as a healthy run that just found failures — this must NOT read as a broken
    # remote run (bin/test:290 only exits nonzero on 0 runs when every shard crashed).
    export REMOTE_RC=1 REMOTE_OUT=$'Run options: ...\nFooTest#test_bar:\n  boom\n5 runs, 5 assertions, 1 failures, 0 errors\n'
    "$sh_under_test" "$rtest" bin/test test/foo_test.rb
  ) >"$out" 2>"$err"
  rc=$?
  if ruby -rjson -e 'rows = File.readlines(ARGV.first).map { |l| JSON.parse(l) }; exit(rows.size == 1 && rows.first.values_at("host", "reruns", "rc") == ["gfew", 1, 0])' "$work/home/.local/state/rbuild.jsonl"; then
    pass "call log: one remote run with one local file retry"
  else
    fail "call log: incorrect remote run or local retry count"
  fi
  if [ "$rc" != 75 ]; then
    pass "0-runs condition: a normal failing remote run (rc 1, real summary) does not exit 75"
  else
    fail "0-runs condition: exited 75 for a normal test failure (err: $(cat "$err"))"
  fi
  if grep -q 'class(es) failed on gfew; rerunning locally' "$err"; then
    pass "0-runs condition: reached the failed-class rerun path"
  else
    fail "0-runs condition: never reached the failed-class rerun path (err: $(cat "$err"))"
  fi
  if grep -q 'LOCAL_RUN.*test/foo_test\.rb' "$work/local.log" 2>/dev/null; then
    pass "0-runs condition: reran the failed file locally"
  else
    fail "0-runs condition: did not rerun test/foo_test.rb locally"
  fi
}

# --- 7. a failed test file with a space in its name isn't word-split on rerun -------------------
test_rtest_space_filenames() {
  local work="$tmp/rtest_space" rtest="$here/../rtest" rc
  rtest_fixture "$work"
  cat > "$work/repo/test/foo bar_test.rb" <<'RB'
class FooBarTest < Minitest::Test
end
RB
  cat > "$work/repo/test/cargo helper_test.rb" <<'RB'
class CargoHelperTest < Minitest::Test
  system("cargo test")
end
RB
  (
    cd "$work/repo" || exit 99
    export HOME="$work/home" PATH="$work/stubs:$PATH" RBUILD_RSYNC="$work/stubs/rsync"
    export RBUILD_REMOTE_ONLY=1 RTEST_HOST=gfew
    export SSH_LOG="$work/ssh.log" LOCAL_LOG="$work/local.log" LOCAL_RC=0
    export REMOTE_RC=1 REMOTE_OUT=$'FooBarTest#test_a:\nCargoHelperTest#test_b:\n5 runs, 5 assertions, 2 failures, 0 errors\n'
    "$sh_under_test" "$rtest" bin/test "test/foo bar_test.rb" "test/cargo helper_test.rb"
  ) >"$work/out" 2>"$work/err"
  rc=$?
  if grep -qF 'LOCAL_RUN argc=1:test/foo bar_test.rb' "$work/local.log" 2>/dev/null; then
    pass "space filenames: the local rerun received the spaced path as one argument"
  else
    fail "space filenames: the local rerun word-split the spaced path (log: $(cat "$work/local.log" 2>/dev/null))"
  fi
  # If the spaced path had split into two nonexistent file args, grep -l on them would silently
  # match nothing (2>/dev/null): cargo_files would end up empty and this message would never
  # print at all, same as it didn't before this fix (verified: reverting it reproduces exactly
  # that — rc 0, no "rerunning on gfew" line, no cargo rerun attempted).
  if grep -qF 'rerunning on gfew (they run cargo):' "$work/err"; then
    pass "space filenames: the cargo-file grep still found the spaced cargo test path"
  else
    fail "space filenames: the cargo rerun never fired — the spaced path split into nonexistent args (err: $(cat "$work/err"))"
  fi
  if grep -qF 'cargo helper_test.rb' "$work/local.log" 2>/dev/null; then
    fail "space filenames: the cargo-only file also ran locally (local.log: $(cat "$work/local.log"))"
  else
    pass "space filenames: the cargo-only file was excluded from the local rerun"
  fi
  # rc 0 would mean this never reached rc_remote/rc_local at all (e.g. the old code's cargo/local
  # split silently dropping both files): assert it actually ran both reruns and reported failure.
  if [ "$rc" -ne 0 ]; then
    pass "space filenames: the overall rerun still reports the (stubbed) local/cargo failure"
  else
    fail "space filenames: exited 0 without actually rerunning anything"
  fi
}

# --- 5. an absolute bin/test is normalized to "bin/test" before it reaches the remote host ------
test_rtest_absolute_path() {
  local work="$tmp/rtest_abspath" rtest="$here/../rtest" root abspath rc
  rtest_fixture "$work"
  root=$(cd "$work/repo" && git rev-parse --show-toplevel)
  abspath="$root/bin/test"
  (
    cd "$work/repo" || exit 99
    export HOME="$work/home" PATH="$work/stubs:$PATH" RBUILD_RSYNC="$work/stubs/rsync"
    export RTEST_HOST=gfew
    export SSH_LOG="$work/ssh.log"
    export REMOTE_RC=0 REMOTE_OUT=$'3 runs, 3 assertions, 0 failures, 0 errors\n'
    "$sh_under_test" "$rtest" "$abspath"
  ) >"$work/out" 2>"$work/err"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "absolute path: a passing remote run exits 0"
  else
    fail "absolute path: exited $rc (err: $(cat "$work/err"))"
  fi
  if [ -s "$work/ssh.log" ] && grep -qF "$root" "$work/ssh.log"; then
    fail "absolute path: the worktree's absolute path reached the remote command: $(cat "$work/ssh.log")"
  else
    pass "absolute path: the worktree's absolute path did not reach the remote command"
  fi
  if grep -q 'bin/test' "$work/ssh.log" 2>/dev/null; then
    pass "absolute path: the remote command was sent the relative \"bin/test\""
  else
    fail "absolute path: \"bin/test\" never reached the remote command: $(cat "$work/ssh.log" 2>/dev/null)"
  fi
}

# --- 2. Ctrl-C / TERM exit 130/143, no fall-through -------------------------------------------
test_signals() {
  local work="$tmp/signals" sig want rc out t
  # pass printed "ok" for a skip too, so a Mac without coreutils (no timeout) looked green even
  # though this test never ran: a skip must print skip, not ok. gtimeout (Homebrew coreutils) is
  # tried too before giving up.
  t=$(command -v timeout || command -v gtimeout) || { printf '  skip - signals (no timeout)\n'; return; }
  # BusyBox timeout (Alpine) has no --preserve-status: the signal would be reported as a timeout
  # failure rather than the real exit code, so skip there too instead of asserting the wrong thing.
  "$t" --help 2>&1 | grep -q preserve-status || { printf '  skip - signals (no --preserve-status)\n'; return; }
  mkdir -p "$work/locks"
  cat > "$work/harness.sh" <<SH
#!/bin/bash
set -uo pipefail
source "$here/remote.sh"
LOCKS="$work/locks"
take_slot gfew || exit 2
out=\$(mktemp)
sleep 20   # stand-in for the ssh call this is interrupting
echo "FELL THROUGH TO LOCAL RERUN" >&2
exit 0
SH
  chmod +x "$work/harness.sh"
  for sig in INT TERM; do
    want=$([ "$sig" = INT ] && echo 130 || echo 143)
    out="$work/out.$sig"
    "$t" --preserve-status --signal="$sig" 1 "$work/harness.sh" >"$out" 2>&1
    rc=$?
    if [ "$rc" = "$want" ]; then pass "signal $sig: exited $rc"; else fail "signal $sig: exited $rc, want $want"; fi
    if grep -q 'FELL THROUGH' "$out"; then fail "signal $sig: fell through to the code after the interrupted run"; else pass "signal $sig: did not fall through"; fi
  done
  if [ -n "$(find "$work/locks" -mindepth 1 2>/dev/null)" ]; then
    fail "signals: a lock dir was left behind after being killed"
  else
    pass "signals: lock released on both signals"
  fi
}

# --- 3. two concurrent take_slot callers never both hold one slot ------------------------------
test_take_slot_race() {
  local work="$tmp/race" workers=15 duration=4 i total f
  mkdir -p "$work/locks" "$work/markers"
  : > "$work/violations"
  cat > "$work/worker.sh" <<SH
#!/bin/bash
set -uo pipefail
source "$here/remote.sh"
LOCKS="$work/locks"
end=\$(( \$(date +%s) + $duration ))
iters=0
while [ "\$(date +%s)" -lt "\$end" ]; do
  if take_slot coop; then
    iters=\$((iters + 1))
    : > "$work/markers/\$\$"
    sleep 0.03
    cnt=\$(find "$work/markers" -type f 2>/dev/null | wc -l | tr -d ' ')
    [ "\$cnt" -gt 1 ] && echo "pid=\$\$ holders=\$cnt" >> "$work/violations"
    rm -f "$work/markers/\$\$"
    rm -rf "\$HELD"; HELD=
  fi
done
echo "\$iters" > "$work/iters.\$\$"
SH
  chmod +x "$work/worker.sh"
  for ((i = 0; i < workers; i++)); do "$work/worker.sh" & done
  wait
  total=0
  for f in "$work"/iters.*; do [ -f "$f" ] && total=$((total + $(cat "$f"))); done
  if [ -s "$work/violations" ]; then
    fail "take_slot: $(wc -l < "$work/violations" | tr -d ' ') double-holder event(s) across $total acquisitions"
  else
    pass "take_slot: $workers racers, $total acquisitions of one slot, zero double-holders"
  fi
  if [ -n "$(find "$work/locks" -mindepth 1 2>/dev/null)" ]; then
    fail "take_slot: a lock dir was left behind"
  else
    pass "take_slot: no leftover lock dirs"
  fi
}

# --- 6. a dead-pid stale lock being reaped by racers never hands out two slots -----------------
# Unlike test_take_slot_race (workers always release cleanly, so lock_stale's pid branch never
# fires), this seeds a real dead-pid lock up front and has workers occasionally "crash" (exit
# holding the slot) so new dead-pid locks keep forming for the rest of the run — the only way to
# keep driving processes through the reap branch instead of a plain mkdir on a never-used dir.
test_stale_reap() {
  local work="$tmp/stale_reap" workers=10 duration=4 crash_every=3 deadpid i
  mkdir -p "$work/locks" "$work/markers"
  : > "$work/violations"
  # A guaranteed-dead pid: fork a no-op child and wait for it, so kill -0 fails reliably (not at
  # the mercy of real pid reuse within the test's short runtime).
  ( : ) & deadpid=$!
  wait "$deadpid" 2>/dev/null
  mkdir -p "$work/locks/coop.1"
  printf '%s\n' "$deadpid" > "$work/locks/coop.1/pid"
  cat > "$work/worker.sh" <<SH
#!/bin/bash
set -uo pipefail
source "$here/remote.sh"
LOCKS="$work/locks"
end=\$(( \$(date +%s) + $duration ))
iters=0
while [ "\$(date +%s)" -lt "\$end" ]; do
  if take_slot coop; then
    iters=\$((iters + 1))
    : > "$work/markers/\$\$"
    sleep 0.03
    cnt=\$(find "$work/markers" -type f 2>/dev/null | wc -l | tr -d ' ')
    [ "\$cnt" -gt 1 ] && echo "pid=\$\$ holders=\$cnt" >> "$work/violations"
    rm -f "$work/markers/\$\$"
    if [ \$(( iters % $crash_every )) -eq 0 ]; then exit 0; fi
    rm -rf "\$HELD"; HELD=
  fi
done
SH
  chmod +x "$work/worker.sh"
  for ((i = 0; i < workers; i++)); do "$work/worker.sh" 2>>"$work/stderr" & done
  wait
  if [ -s "$work/violations" ]; then
    fail "stale reap: $(wc -l < "$work/violations" | tr -d ' ') double-holder event(s) reaping a dead-pid lock"
  else
    pass "stale reap: $workers racers against a dead-pid lock, zero double-holders"
  fi
  if [ -n "$(find "$work/locks" -mindepth 1 -maxdepth 1 \( -name '*.stale.*' -o -name '*.reap' \) 2>/dev/null)" ]; then
    fail "stale reap: a .stale./.reap scratch dir was left behind"
  else
    pass "stale reap: no leftover .stale./.reap scratch dirs"
  fi
}

# --- 7. prune_remote deletes stale dirs by age and by free-space floor, keeping current/active -
test_prune_remote() {
  local work="$tmp/prune" base="$tmp/prune/home/tmp/rcargo"
  mkdir -p "$base/current-11111111" "$base/active-22222222" "$base/stale-33333333" "$base/old-44444444" "$work/stubs"
  # Give stale-33333333 an mtime 5 days ago, old-44444444 an mtime 1 hour ago, active-22222222 now.
  touch -t "$(date -v-5d +%Y%m%d%H%M 2>/dev/null || date -d '5 days ago' +%Y%m%d%H%M)" "$base/stale-33333333"
  touch -t "$(date -v-1H +%Y%m%d%H%M 2>/dev/null || date -d '1 hour ago' +%Y%m%d%H%M)" "$base/old-44444444"
  # Stub ssh runs the remote command locally against $work/home, with a stub df for floor testing.
  # Use -c (not -lc) on the inner shell so login profiles don't reset PATH ahead of $TEST_DF_DIR.
  cat > "$work/stubs/ssh" <<'SH'
#!/bin/bash
while [ $# -gt 1 ]; do shift; done
HOME="$TEST_HOME" PATH="$TEST_DF_DIR:$PATH" SHELL="$TEST_SH" /bin/bash -c "$1"
SH
  cat > "$work/stubs/shwrap" <<'SH'
#!/bin/bash
[ "${1:-}" = "-lc" ] && shift
exec /bin/bash -c "$@"
SH
  chmod +x "$work/stubs/ssh" "$work/stubs/shwrap"
  # Phase 1: plenty of free space (500 GB) -> only stale (>3d) removed; old (1h), active, current kept.
  mkdir -p "$work/df_plenty" "$work/df_low"
  cat > "$work/df_plenty/df" <<'SH'
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk 1048576000 524288000 524288000 50%% /\n'
SH
  chmod +x "$work/df_plenty/df"
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    TEST_HOME="$work/home" TEST_DF_DIR="$work/df_plenty" TEST_SH="$work/stubs/shwrap" \
      RBUILD_PRUNE_DAYS=3 RBUILD_MIN_FREE_GB=100 \
      prune_remote gfew current-11111111
  )
  if [ ! -d "$base/stale-33333333" ]; then pass "prune_remote age: >3d dir removed"; else fail "prune_remote age: stale dir still present"; fi
  if [ -d "$base/old-44444444" ]; then pass "prune_remote age: 1h dir kept when space ok"; else fail "prune_remote age: 1h dir deleted early"; fi
  if [ -d "$base/active-22222222" ]; then pass "prune_remote age: active dir kept"; else fail "prune_remote age: active dir deleted"; fi
  if [ -d "$base/current-11111111" ]; then pass "prune_remote age: current dir kept"; else fail "prune_remote age: current dir deleted"; fi

  # Phase 2: low free space (50 GB < 100 GB) -> inactive old (1h) removed; active (<10m) and current kept.
  cat > "$work/df_low/df" <<'SH'
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk 1048576000 996147200 52428800 95%% /\n'
SH
  chmod +x "$work/df_low/df"
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    TEST_HOME="$work/home" TEST_DF_DIR="$work/df_low" TEST_SH="$work/stubs/shwrap" \
      RBUILD_PRUNE_DAYS=3 RBUILD_MIN_FREE_GB=100 \
      prune_remote gfew current-11111111
  )
  if [ ! -d "$base/old-44444444" ]; then pass "prune_remote floor: 1h inactive dir removed under 100 GB"; else fail "prune_remote floor: 1h dir still present"; fi
  if [ -d "$base/active-22222222" ]; then pass "prune_remote floor: <10m active dir protected"; else fail "prune_remote floor: active dir deleted"; fi
  if [ -d "$base/current-11111111" ]; then pass "prune_remote floor: current dir protected"; else fail "prune_remote floor: current dir deleted"; fi
}

# --- 8. prune_remote: RBUILD_PRUNE_DAYS=0/RBUILD_MIN_FREE_GB=0 no-op, oldest-first deletion that
#        stops once space recovers, leading-zero days, and symlinks are never touched -----------
# expect_nextest WANT ARGS...: to_nextest ARGS gives WANT ("-" means it must refuse).
expect_nextest() {
  local want=$1 got
  shift
  # shellcheck source=bin/rbuild/nextest.sh
  source "$here/nextest.sh"
  if to_nextest "$@"; then got=$(printf '%q ' "${NEXTEST[@]}"); got=${got% }; else got=-; fi
  if [ "$got" = "$want" ]; then pass "rcargo $* -> $want"; else fail "rcargo $*: got [$got], want [$want]"; fi
}

test_to_nextest() {
  expect_nextest 'nextest run --no-tests=warn -p botsun-front' test -p botsun-front
  expect_nextest 'nextest run --no-tests=warn -p botsun-front --test it friend_' test -p botsun-front --test it friend_
  expect_nextest 'nextest run --no-tests=warn -p botsun-front --lib admin::doctor --no-capture -j 1 -- --ignored' \
    test -p botsun-front --lib admin::doctor -- --nocapture --ignored --test-threads=1
  expect_nextest - test -p botsun-front --lib admin::doctor -- --exact
  expect_nextest 'nextest run --no-tests=warn --package=x name\ with\ space' test --package=x 'name with space'
  expect_nextest 'nextest run --no-tests=warn -p x -- --skip slow' test -p x -- --skip slow
  expect_nextest - test --workspace
  expect_nextest - test --workspace --no-run
  expect_nextest - test -p x --doc
  expect_nextest - test -p x --no-run
  expect_nextest - test -p x -- --format json
  expect_nextest - test -p
  expect_nextest - build -p x
  expect_nextest - clippy -p x -- -D warnings
  # args_look_secret: a FOO=secret argument anywhere, not only first, hides the args.
  source "$here/nextest.sh"
  args_look_secret nextest run -p x FOO=hunter2 && pass "args_look_secret: later FOO= argument" || fail "args_look_secret missed a later FOO= argument"
  args_look_secret nextest run -p x -Hghp_FAKE && pass "args_look_secret: glued -H token" || fail "args_look_secret missed a glued -H token"
  args_look_secret nextest run -p botsun-front --ask-me && fail "args_look_secret: plain --ask-me flagged" || pass "args_look_secret: plain flags pass"
  # NEXTEST_TARGETED tells rcargo whether cargo test would have run doctests.
  source "$here/nextest.sh"
  to_nextest test -p x && [ "$NEXTEST_TARGETED" = 0 ] && pass "untargeted test -p leaves NEXTEST_TARGETED=0" || fail "untargeted test -p: NEXTEST_TARGETED=$NEXTEST_TARGETED"
  to_nextest test -p x --lib && [ "$NEXTEST_TARGETED" = 1 ] && pass "--lib sets NEXTEST_TARGETED=1" || fail "--lib: NEXTEST_TARGETED=$NEXTEST_TARGETED"
  to_nextest test -p x --test=it && [ "$NEXTEST_TARGETED" = 1 ] && pass "--test=it sets NEXTEST_TARGETED=1" || fail "--test=it: NEXTEST_TARGETED=$NEXTEST_TARGETED"
  # rcargo: an untargeted call in a workspace with doctests stays cargo test.
  local ws=$tmp/doctest-ws
  mkdir -p "$ws/rust/crates/x/src"
  printf '/// ```\n/// assert!(true);\n/// ```\npub fn f() {}\n' > "$ws/rust/crates/x/src/lib.rs"
  has_doctests "$ws" && pass "has_doctests finds a /// fence" || fail "has_doctests missed a /// fence"
  printf 'pub fn f() {}\n' > "$ws/rust/crates/x/src/lib.rs"
  has_doctests "$ws" && fail "has_doctests: no fence but found one" || pass "has_doctests: no fence"
  # #![doc = include_str!(...)] pulls in a file (e.g. README.md) as the crate's doc comment: the
  # included file may itself have a fence cargo test would run as a doctest, so this counts too
  # even though there's no literal /// or //! fence in the .rs file itself.
  printf '#![doc = include_str!("../../../README.md")]\npub fn f() {}\n' > "$ws/rust/crates/x/src/lib.rs"
  has_doctests "$ws" && pass "has_doctests finds a doc = include_str! attribute" || fail "has_doctests missed a doc = include_str! attribute"
}

test_prune_remote_edge_cases() {
  local work="$tmp/prune2" base="$tmp/prune2/home/tmp/rcargo" symlink_target="$tmp/prune2/elsewhere"
  mkdir -p "$base" "$work/stubs" "$symlink_target"
  : > "$symlink_target/keepme"

  cat > "$work/stubs/ssh_boom" <<'SH'
#!/bin/bash
# A prune_remote that correctly no-ops for DAYS=0/MIN_FREE_GB=0 must never even invoke ssh.
echo BOOM >> "$BOOM_LOG"
exit 1
SH
  chmod +x "$work/stubs/ssh_boom"

  # --- 8a. RBUILD_PRUNE_DAYS=0 and RBUILD_MIN_FREE_GB=0: no-op, no ssh call at all -------------
  mkdir -p "$base/ancient-99999999"
  touch -t "$(date -v-30d +%Y%m%d%H%M 2>/dev/null || date -d '30 days ago' +%Y%m%d%H%M)" "$base/ancient-99999999"
  BOOM_LOG="$work/boom.log"; : > "$BOOM_LOG"
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh_boom")
    BOOM_LOG="$BOOM_LOG" RBUILD_PRUNE_DAYS=0 RBUILD_MIN_FREE_GB=0 RBUILD_MAX_DIRS=0 prune_remote gfew current-00000000
  )
  if [ -d "$base/ancient-99999999" ]; then pass "prune_remote DAYS=0/MIN_FREE_GB=0: dir untouched"; else fail "prune_remote DAYS=0/MIN_FREE_GB=0: dir was deleted"; fi
  if [ ! -s "$BOOM_LOG" ]; then pass "prune_remote DAYS=0/MIN_FREE_GB=0: never called ssh"; else fail "prune_remote DAYS=0/MIN_FREE_GB=0: called ssh anyway"; fi
  rm -rf "$base/ancient-99999999"

  # --- 8b. leading-zero RBUILD_PRUNE_DAYS ("08") must not blow up bash/dash's octal arithmetic ---
  cat > "$work/stubs/ssh" <<'SH'
#!/bin/bash
while [ $# -gt 1 ]; do shift; done
HOME="$TEST_HOME" /bin/bash -c "$1"
SH
  chmod +x "$work/stubs/ssh"
  mkdir -p "$base/octal-aaaaaaaa"
  touch -t "$(date -v-9d +%Y%m%d%H%M 2>/dev/null || date -d '9 days ago' +%Y%m%d%H%M)" "$base/octal-aaaaaaaa"
  err="$work/octal.err"
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    TEST_HOME="$work/home" RBUILD_PRUNE_DAYS=08 RBUILD_MIN_FREE_GB=0 prune_remote gfew current-00000000
  ) 2>"$err"
  if [ ! -d "$base/octal-aaaaaaaa" ]; then pass "prune_remote leading-zero days: >8d dir still removed"; else fail "prune_remote leading-zero days: dir not removed"; fi
  if ! grep -qi 'value too great for base\|arithmetic syntax error' "$err"; then
    pass "prune_remote leading-zero days: no octal arithmetic error"
  else
    fail "prune_remote leading-zero days: octal arithmetic error in stderr: $(cat "$err")"
  fi

  # --- 8c. oldest-first deletion, stopping once free space recovers; a symlink is never touched -
  rm -rf "$base"; mkdir -p "$base"
  mkdir -p "$base/current-00000000" "$base/oldest-11111111" "$base/older-22222222" "$base/newest-33333333"
  ln -s "$symlink_target" "$base/linked-44444444"
  touch -t "$(date -v-5d +%Y%m%d%H%M 2>/dev/null || date -d '5 days ago' +%Y%m%d%H%M)" "$base/oldest-11111111"
  touch -t "$(date -v-4d +%Y%m%d%H%M 2>/dev/null || date -d '4 days ago' +%Y%m%d%H%M)" "$base/older-22222222"
  touch -t "$(date -v-3d +%Y%m%d%H%M 2>/dev/null || date -d '3 days ago' +%Y%m%d%H%M)" "$base/newest-33333333"
  touch -h -t "$(date -v-30d +%Y%m%d%H%M 2>/dev/null || date -d '30 days ago' +%Y%m%d%H%M)" "$base/linked-44444444" 2>/dev/null || true
  mkdir -p "$work/df_dyn"
  cat > "$work/df_dyn/df" <<SH
#!/bin/bash
base="\$HOME/tmp/rcargo"
extra=\$(find "\$base" -mindepth 1 -maxdepth 1 -type d ! -name 'current-*' 2>/dev/null | wc -l | tr -d ' ')
avail_gb=\$(( 40 + (3 - extra) * 30 ))
avail_kb=\$(( avail_gb * 1048576 ))
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk 1048576000 0 %d 50%%%% /\n' "\$avail_kb"
SH
  chmod +x "$work/df_dyn/df"
  cat > "$work/stubs/ssh_dyn" <<'SH'
#!/bin/bash
while [ $# -gt 1 ]; do shift; done
HOME="$TEST_HOME" PATH="$TEST_DF_DIR:$PATH" /bin/bash -c "$1"
SH
  chmod +x "$work/stubs/ssh_dyn"
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh_dyn")
    TEST_HOME="$work/home" TEST_DF_DIR="$work/df_dyn" \
      RBUILD_PRUNE_DAYS=0 RBUILD_MIN_FREE_GB=100 \
      prune_remote gfew current-00000000
  )
  if [ ! -d "$base/oldest-11111111" ]; then pass "prune_remote oldest-first: oldest dir removed first"; else fail "prune_remote oldest-first: oldest dir still present"; fi
  if [ ! -d "$base/older-22222222" ]; then pass "prune_remote oldest-first: older dir removed second"; else fail "prune_remote oldest-first: older dir still present"; fi
  if [ -d "$base/newest-33333333" ]; then pass "prune_remote oldest-first: stopped once free space recovered (newest kept)"; else fail "prune_remote oldest-first: newest dir deleted even though space had recovered"; fi
  if [ -L "$base/linked-44444444" ] && [ -d "$symlink_target" ] && [ -f "$symlink_target/keepme" ]; then
    pass "prune_remote symlink safety: symlink entry and its target survive"
  else
    fail "prune_remote symlink safety: symlink or its target was removed"
  fi
  # --- 8d. RBUILD_MAX_DIRS keeps the newest N by last sync; current and active dirs are spared --
  rm -rf "$base"; mkdir -p "$base"
  ago() { date -v-"$1"H +%Y%m%d%H%M 2>/dev/null || date -d "$1 hours ago" +%Y%m%d%H%M; }
  for spec in current-00000000:10 one-11111111:1 two-22222222:2 three-33333333:3 four-44444444:4 busy-55555555:9; do
    b=${spec%%:*}; h=${spec#*:}
    mkdir -p "$base/$b"
    touch -t "$(ago "$h")" "$base/$b/.rbuild-active"
    touch -t "$(ago 20)" "$base/$b"
  done
  mkdir -p "$base/busy-55555555/rust/target"
  touch -t "$(ago 20)" "$base/busy-55555555"
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    TEST_HOME="$work/home" RBUILD_PRUNE_DAYS=0 RBUILD_MIN_FREE_GB=0 RBUILD_MAX_DIRS=3 \
      prune_remote gfew current-00000000
  )
  # The current dir is synced (its marker touched) first, so it is one of the newest three.
  if [ -d "$base/one-11111111" ] && [ -d "$base/two-22222222" ]; then
    pass "prune_remote max dirs: newest by last sync kept"
  else
    fail "prune_remote max dirs: a newest dir was deleted"
  fi
  if [ ! -d "$base/three-33333333" ] && [ ! -d "$base/four-44444444" ]; then pass "prune_remote max dirs: dirs beyond the cap removed"; else fail "prune_remote max dirs: a dir beyond the cap is still present"; fi
  if [ -d "$base/current-00000000" ]; then pass "prune_remote max dirs: current dir kept past the cap"; else fail "prune_remote max dirs: current dir deleted"; fi
  if [ -d "$base/busy-55555555" ]; then pass "prune_remote max dirs: active dir kept past the cap"; else fail "prune_remote max dirs: active dir deleted"; fi
}

# --- 9. sync_to: a locally deleted/renamed file, and a name-excluded file an earlier sync already
#        shipped, both vanish from the remote tree on the next sync -----------------------------
# A real (not stubbed) local-to-local rsync transport: sync_to's "${SSH[@]}" calls become a plain
# `sh -c CMD` (or, for rsync's own -e invocation, an exec of its --server argv) rooted at a fake
# $HOME instead of a real remote host. This is the P2 fix itself under test (rsync --delete is a
# no-op against --files-from; --include-from/--delete-excluded is not) -- a stub that just records
# "rsync was called with --delete" would still pass with the old, broken flags.
test_sync_to_delete() {
  local work="$tmp/sync_delete" repo fakehome dest
  repo="$work/repo"; fakehome="$work/fakehome"
  mkdir -p "$repo/sub" "$work/stubs" "$fakehome"
  (cd "$repo" && git init -q && git config user.email t@t.example && git config user.name t)
  echo root > "$repo/keep.txt"
  echo nested > "$repo/sub/keep2.txt"
  echo gone > "$repo/to_delete.txt"
  (cd "$repo" && git add -A)
  rm "$repo/to_delete.txt" # locally deleted, still in git's index (an unstaged delete)

  cat > "$work/stubs/ssh" <<SH
#!/bin/bash
shift
[ "\$1" = true ] && exit 0
cd "$fakehome" || exit 1
if [ \$# -eq 1 ]; then exec /bin/sh -c "\$1"; else exec "\$@"; fi
SH
  chmod +x "$work/stubs/ssh"
  dest="$fakehome/tmp/rcargo/sync1"

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    sync_to fakehost "$repo" sync1
  )
  if [ -f "$dest/keep.txt" ] && [ -f "$dest/sub/keep2.txt" ]; then
    pass "sync_to delete: first sync shipped the tracked files"
  else
    fail "sync_to delete: first sync missing tracked files ($(find "$dest" 2>/dev/null))"
  fi
  if [ ! -e "$dest/to_delete.txt" ]; then
    pass "sync_to delete: a file git still indexes after an unstaged local delete never reaches the remote tree"
  else
    fail "sync_to delete: the locally deleted file was synced anyway"
  fi

  # A file an earlier (buggy, --files-from-based) sync already shipped, now name-excluded: plant it
  # straight on the "remote" side, as if that earlier sync had put it there.
  mkdir -p "$dest/sub"
  echo leftover > "$dest/leftover.pem"
  echo leftoverenv > "$dest/sub/.env"

  mv "$repo/keep.txt" "$repo/renamed.txt"
  (cd "$repo" && git add -A)
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    sync_to fakehost "$repo" sync1
  )
  if [ -f "$dest/renamed.txt" ] && [ ! -e "$dest/keep.txt" ]; then
    pass "sync_to delete: a locally renamed file replaces the old name on the remote tree"
  else
    fail "sync_to delete: rename didn't take (renamed.txt present: $([ -f "$dest/renamed.txt" ] && echo yes || echo no), old keep.txt gone: $([ -e "$dest/keep.txt" ] && echo no || echo yes))"
  fi
  if [ ! -e "$dest/leftover.pem" ] && [ ! -e "$dest/sub/.env" ]; then
    pass "sync_to delete: name-excluded leftovers already on the remote tree from an earlier sync are removed"
  else
    fail "sync_to delete: excluded leftovers were not cleaned up (leftover.pem gone: $([ -e "$dest/leftover.pem" ] && echo no || echo yes), sub/.env gone: $([ -e "$dest/sub/.env" ] && echo no || echo yes))"
  fi
}

# --- 9b. sync_to: rsync's 'P' (protect) filters keep remote-only build state (rust/target,
#         cc-tmp, tmp, the .rbuild-active marker) alive across --delete-excluded, while a stale
#         tracked-then-deleted source file is still removed (this is the P1 fix) ----------------
# Same real local-to-local rsync transport as test_sync_to_delete. Plants files the way an actual
# remote build would -- cargo writing into rust/target/ because no CARGO_TARGET_DIR is set, coop's
# TMPDIR-routed cc-tmp/, remote_env's own tmp/ -- directly in the destination (as if a prior sync
# and build had already put them there), then re-syncs and checks they're untouched. The marker is
# given distinguishing content first: sync_to always touches it after a successful sync regardless
# of whether rsync protected it, so a bare existence check would pass even if rsync had deleted and
# recreated it empty; checking the content survived rules that out.
test_sync_to_protect() {
  local work="$tmp/sync_protect" repo fakehome dest
  repo="$work/repo"; fakehome="$work/fakehome"
  mkdir -p "$repo" "$work/stubs" "$fakehome"
  (cd "$repo" && git init -q && git config user.email t@t.example && git config user.name t)
  echo root > "$repo/keep.txt"
  echo stale > "$repo/stale.txt"
  (cd "$repo" && git add -A)

  cat > "$work/stubs/ssh" <<SH
#!/bin/bash
shift
[ "\$1" = true ] && exit 0
cd "$fakehome" || exit 1
if [ \$# -eq 1 ]; then exec /bin/sh -c "\$1"; else exec "\$@"; fi
SH
  chmod +x "$work/stubs/ssh"
  dest="$fakehome/tmp/rcargo/sync3"

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    sync_to fakehost "$repo" sync3
  )

  # Plant remote-only build state as if an earlier sync+build had already left it behind, plus a
  # distinguishing canary in the marker sync_to itself just touched (see comment above).
  mkdir -p "$dest/rust/target" "$dest/cc-tmp" "$dest/tmp"
  echo cached > "$dest/rust/target/x"
  echo cached > "$dest/cc-tmp/x"
  echo cached > "$dest/tmp/x"
  echo canary > "$dest/.rbuild-active"

  rm "$repo/stale.txt" # locally deleted, still in git's index (an unstaged delete)
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    sync_to fakehost "$repo" sync3
  )

  if [ -f "$dest/rust/target/x" ] && [ -f "$dest/cc-tmp/x" ] && [ -f "$dest/tmp/x" ]; then
    pass "sync_to protect: remote-only build state (rust/target, cc-tmp, tmp) survives --delete-excluded"
  else
    fail "sync_to protect: remote-only build state was deleted (target: $([ -f "$dest/rust/target/x" ] && echo ok || echo gone), cc-tmp: $([ -f "$dest/cc-tmp/x" ] && echo ok || echo gone), tmp: $([ -f "$dest/tmp/x" ] && echo ok || echo gone))"
  fi
  if [ -f "$dest/.rbuild-active" ] && [ "$(cat "$dest/.rbuild-active" 2>/dev/null)" = canary ]; then
    pass "sync_to protect: the .rbuild-active marker survives --delete-excluded (not deleted-then-recreated empty)"
  else
    fail "sync_to protect: the .rbuild-active marker was deleted (content: $(cat "$dest/.rbuild-active" 2>/dev/null))"
  fi
  if [ ! -e "$dest/stale.txt" ]; then
    pass "sync_to protect: a stale tracked-then-deleted source file is still removed"
  else
    fail "sync_to protect: stale.txt should have been deleted but wasn't"
  fi
}

# --- 9b-fallback. sync_to: the protect filters also hold up in the fallback (no .git) branch,
#         which uses its own plain --exclude flags instead of --include-from/--delete-excluded
#         against a file list -- test_sync_to_protect above only ever exercises the git-list call
#         (this is the P3-4 fix) -----------------------------------------------------------------
test_sync_to_protect_fallback() {
  local work="$tmp/sync_protect_fallback" repo fakehome dest
  repo="$work/repo"; fakehome="$work/fakehome"
  mkdir -p "$repo" "$work/stubs" "$fakehome"
  # No `git init`: sync_to's `git ls-files` call fails here (no .git), so this exercises the
  # plain-tree-copy fallback branch and its own protect_filters usage.
  echo root > "$repo/keep.txt"

  cat > "$work/stubs/ssh" <<SH
#!/bin/bash
shift
[ "\$1" = true ] && exit 0
cd "$fakehome" || exit 1
if [ \$# -eq 1 ]; then exec /bin/sh -c "\$1"; else exec "\$@"; fi
SH
  chmod +x "$work/stubs/ssh"
  dest="$fakehome/tmp/rcargo/sync5"

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    sync_to fakehost "$repo" sync5
  )
  if [ -f "$dest/keep.txt" ]; then
    pass "sync_to protect (fallback): first sync (no .git) shipped the tracked file"
  else
    fail "sync_to protect (fallback): first sync missing keep.txt ($(find "$dest" 2>/dev/null))"
  fi

  # Plant remote-only build state as if an earlier sync+build had already left it behind, same as
  # test_sync_to_protect does for the git-list branch.
  mkdir -p "$dest/rust/target"
  echo cached > "$dest/rust/target/x"

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    sync_to fakehost "$repo" sync5
  )
  if [ -f "$dest/rust/target/x" ]; then
    pass "sync_to protect (fallback): rust/target survives --delete-excluded with no .git present"
  else
    fail "sync_to protect (fallback): rust/target was deleted in the no-.git fallback branch"
  fi
}

# --- 9c. sync_to: tracked filenames with rsync-wildcard characters ('x[1].txt', 'f*') are shipped
#         by exact name, a gitignored sibling ('fz') that an unescaped 'f*' would also match is
#         not, a tracked filename containing a literal backslash and none of *, ?, [ is shipped
#         and matched literally rather than as a dead escape sequence, and a tracked filename
#         containing a literal newline survives the NUL-terminated include list (this is the P2
#         fix) --------------------------------------------------------------------------------
test_sync_to_escaping() {
  local work="$tmp/sync_escaping" repo fakehome dest nl_name nl_ok
  repo="$work/repo"; fakehome="$work/fakehome"
  mkdir -p "$repo" "$work/stubs" "$fakehome"
  (cd "$repo" && git init -q && git config user.email t@t.example && git config user.name t)
  printf 'bracket\n' > "$repo/x[1].txt"
  printf 'star\n' > "$repo/f*"
  printf 'plain\n' > "$repo/fz"
  printf 'fz\n' > "$repo/.gitignore"
  # A literal backslash with none of *, ? or [ : rsync only treats a pattern as a wildcard (and so
  # only reads a backslash in it as an escape character) once one of those three is present, so
  # this name must be sent unescaped and still matched literally (this is the P3 fix).
  printf 'backslash\n' > "$repo/a\\b.txt"
  nl_ok=1
  nl_name=$'weird\nname.txt'
  printf 'newline\n' > "$repo/$nl_name" 2>/dev/null || nl_ok=0
  (cd "$repo" && git add -A)

  cat > "$work/stubs/ssh" <<SH
#!/bin/bash
shift
[ "\$1" = true ] && exit 0
cd "$fakehome" || exit 1
if [ \$# -eq 1 ]; then exec /bin/sh -c "\$1"; else exec "\$@"; fi
SH
  chmod +x "$work/stubs/ssh"
  dest="$fakehome/tmp/rcargo/sync4"

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    sync_to fakehost "$repo" sync4
  )

  if [ -f "$dest/x[1].txt" ] && [ "$(cat "$dest/x[1].txt" 2>/dev/null)" = bracket ]; then
    pass "sync_to escaping: a tracked 'x[1].txt' (bracket char class) is shipped and matched by exact name"
  else
    fail "sync_to escaping: 'x[1].txt' was not shipped correctly ($(find "$dest" -maxdepth 1 2>/dev/null))"
  fi
  if [ -f "$dest/f*" ] && [ "$(cat "$dest/f*" 2>/dev/null)" = star ]; then
    pass "sync_to escaping: a tracked 'f*' (literal asterisk) is shipped and matched by exact name"
  else
    fail "sync_to escaping: 'f*' was not shipped correctly ($(find "$dest" -maxdepth 1 2>/dev/null))"
  fi
  if [ ! -e "$dest/fz" ]; then
    pass "sync_to escaping: the gitignored sibling 'fz' was not swept in by an unescaped 'f*' wildcard"
  else
    fail "sync_to escaping: 'fz' leaked onto the remote tree even though it's gitignored and never in the include list"
  fi
  if [ -f "$dest/a\\b.txt" ] && [ "$(cat "$dest/a\\b.txt" 2>/dev/null)" = backslash ]; then
    pass "sync_to escaping: a tracked 'a\\b.txt' (literal backslash, no *, ?, or [) is shipped and matched literally, not as an escape-sequence that never matches"
  else
    fail "sync_to escaping: 'a\\b.txt' was not shipped correctly ($(find "$dest" -maxdepth 1 2>/dev/null))"
  fi
  if [ "$nl_ok" = 1 ]; then
    if [ -f "$dest/$nl_name" ] && [ "$(cat "$dest/$nl_name" 2>/dev/null)" = newline ]; then
      pass "sync_to escaping: a tracked filename containing a literal newline survives the NUL-terminated include list"
    else
      fail "sync_to escaping: the newline-named file did not survive sync ($(find "$dest" 2>/dev/null))"
    fi
  else
    pass "sync_to escaping: newline-in-filename unsupported on this filesystem, skipped"
  fi
}

# --- 10. sync_to: the name-based excludes (.env*, *.pem, ...) apply at any depth, nested ios/build
#         and .bundle directories are excluded no matter how deep, a locally deleted file never
#         reaches the file list, and an existing, listed .rbuild-include entry is appended to it
#         (itself still subject to those same excludes, and never an absolute or '..'-escaping
#         path) ------------------------------------------------------------------------------
test_sync_to_filelist() {
  local work="$tmp/sync_filelist" repo from0_line incfrom_line
  repo="$work/repo"
  mkdir -p "$repo/sub/deep" "$repo/generated" "$repo/nested/ios/build" "$repo/vendor/.bundle" "$work/stubs"
  (cd "$repo" && git init -q && git config user.email t@t.example && git config user.name t)
  echo root > "$repo/keep.txt"
  echo nested > "$repo/sub/keep2.txt"
  echo secretenv > "$repo/sub/.env"
  echo deepenv > "$repo/sub/deep/.env"
  echo secretpem > "$repo/sub/deep/secret.pem"
  echo gone > "$repo/to_delete.txt"
  echo vendor > "$repo/generated/vendor.js"
  echo dotdotname > "$repo/sub/a..b.txt"
  echo nestedbuild > "$repo/nested/ios/build/output.o"
  echo bundleconfig > "$repo/vendor/.bundle/config"
  cat > "$repo/.rbuild-include" <<'EOF'
# a generated asset read by a test but gitignored, so git ls-files never lists it on its own
generated/vendor.js
# still subject to the name-based excludes even though it's explicitly listed here
sub/.env
# rejected outright: absolute, and path-traversal
/etc/passwd
../escape
# skipped: doesn't exist under the repo root
nonexistent.txt
# a '..' *substring* that isn't its own path component is a legitimate filename, not rejected
sub/a..b.txt
# a leading './' is normalised, not treated as a distinct (and therefore silently dropped) path
./sub/keep2.txt
EOF
  (cd "$repo" && git add -A)
  rm "$repo/to_delete.txt" # locally deleted, still in git's index (an unstaged delete)

  cat > "$work/stubs/ssh" <<'SH'
#!/bin/bash
shift
[ "$1" = true ] && exit 0
# sync_to's one-time remote-rsync-version probe (P3 fix): answer any "<bin> --version" command
# with a 3.x banner so the probe passes and the real sync call below is reached.
case $1 in *--version) printf 'rsync  version 3.2.7  protocol version 31\n'; exit 0 ;; esac
exit 0
SH
  # Reads its own work dir from $SYNC_TEST_WORK (exported below) at run time, so this heredoc can
  # stay single-quoted (no premature $-expansion of $@/$a by test.sh while writing the stub out).
  cat > "$work/stubs/rsync" <<'SH'
#!/bin/bash
# sync_to's rsync_bin check ("$RSYNC" --version) runs before the real sync call below; answer it
# with a 3.x banner and don't let it clobber rsync.argv (truncated fresh on every other call) so
# the real sync call's own argv/include-from capture below is untouched.
[ "${1:-}" = --version ] && { printf 'rsync  version 3.2.7  protocol version 31\n'; exit 0; }
: > "$SYNC_TEST_WORK/rsync.argv"
for a in "$@"; do printf '%s\n' "$a" >> "$SYNC_TEST_WORK/rsync.argv"; done
for a in "$@"; do
  case $a in
    --include-from=*) cp "${a#--include-from=}" "$SYNC_TEST_WORK/rsync.include" ;;
  esac
done
exit 0
SH
  chmod +x "$work/stubs/ssh" "$work/stubs/rsync"

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    # shellcheck disable=SC2031 # intentional: scoped to this subshell only, so RBUILD_RSYNC/PATH
    # point sync_to's own rsync_bin choice (not just "${SSH[@]}") at the stub too, without
    # touching the outer PATH
    PATH="$work/stubs:$PATH"
    RBUILD_RSYNC="$work/stubs/rsync"
    export SYNC_TEST_WORK="$work"
    sync_to fakehost "$repo" sync2
  )

  if [ -s "$work/rsync.argv" ] && grep -qxF -- '--delete-excluded' "$work/rsync.argv"; then
    pass "sync_to filelist: rsync invoked with --delete-excluded"
  else
    fail "sync_to filelist: --delete-excluded missing from rsync argv: $(cat "$work/rsync.argv" 2>/dev/null)"
  fi
  if grep -qF -- '--include-from=' "$work/rsync.argv" 2>/dev/null && ! grep -qF -- '--files-from=' "$work/rsync.argv" 2>/dev/null; then
    pass "sync_to filelist: uses --include-from, not the old no-op --files-from"
  else
    fail "sync_to filelist: wrong file-selection flag: $(cat "$work/rsync.argv" 2>/dev/null)"
  fi
  from0_line=$(grep -nxF -- '--from0' "$work/rsync.argv" 2>/dev/null | head -1 | cut -d: -f1)
  incfrom_line=$(grep -n -- '^--include-from=' "$work/rsync.argv" 2>/dev/null | head -1 | cut -d: -f1)
  if [ -n "$from0_line" ] && [ -n "$incfrom_line" ] && [ "$from0_line" -lt "$incfrom_line" ]; then
    pass "sync_to filelist: --from0 precedes --include-from (rsync reads a *-from file using whichever splitting mode is in effect when it parses that option)"
  else
    fail "sync_to filelist: --from0 (line ${from0_line:-missing}) must come before --include-from (line ${incfrom_line:-missing}) on rsync's argv"
  fi
  # A remote that answers the version probe with a non-3.x rsync (openrsync) is refused before
  # rsync ever runs.
  mkdir -p "$work/oldstubs"
  printf '#!/bin/bash\nshift\n[ "$1" = true ] && exit 0\ncase $1 in *--version) printf "openrsync: protocol version 29\n"; exit 0 ;; esac\nexit 0\n' > "$work/oldstubs/ssh"
  chmod +x "$work/oldstubs/ssh"
  mv "$work/rsync.argv" "$work/rsync.argv.keep"
  if (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing
    SSH=("$work/oldstubs/ssh")
    # shellcheck disable=SC2031 # scoped to this subshell only
    PATH="$work/stubs:$PATH"
    RBUILD_RSYNC="$work/stubs/rsync"
    export SYNC_TEST_WORK="$work"
    sync_to fakehost "$repo" sync2old
  ) 2>/dev/null; then
    fail "sync_to: a non-3.x remote rsync was accepted"
  elif [ -e "$work/rsync.argv" ]; then
    fail "sync_to: rsync ran against a non-3.x remote rsync"
  else
    pass "sync_to: a non-3.x remote rsync is refused before rsync runs"
  fi
  mv "$work/rsync.argv.keep" "$work/rsync.argv"
  # The stub above copies the raw (NUL-terminated, --from0) include file as-is; convert it to one
  # path per line here so the assertions below can keep using ordinary line-oriented grep.
  [ -f "$work/rsync.include" ] && tr '\0' '\n' < "$work/rsync.include" > "$work/rsync.include.lines"
  if [ -f "$work/rsync.include.lines" ]; then
    if grep -qxF '/keep.txt' "$work/rsync.include.lines" && grep -qxF '/sub/keep2.txt' "$work/rsync.include.lines"; then
      pass "sync_to filelist: tracked files (root and nested) are in the include list"
    else
      fail "sync_to filelist: tracked files missing from the include list: $(cat "$work/rsync.include.lines")"
    fi
    if grep -qxF '/generated/vendor.js' "$work/rsync.include.lines"; then
      pass "sync_to filelist: .rbuild-include's existing, listed file is appended"
    else
      fail "sync_to filelist: .rbuild-include's file never made it into the include list: $(cat "$work/rsync.include.lines")"
    fi
    if grep -qxF '/sub/.env' "$work/rsync.include.lines"; then
      fail "sync_to filelist: .rbuild-include smuggled a name-excluded path into the include list"
    else
      pass "sync_to filelist: a name-excluded .rbuild-include entry is still dropped"
    fi
    if grep -qxF '/etc/passwd' "$work/rsync.include.lines" || grep -qF 'escape' "$work/rsync.include.lines"; then
      fail "sync_to filelist: .rbuild-include's absolute/'..' path wasn't rejected: $(cat "$work/rsync.include.lines")"
    else
      pass "sync_to filelist: .rbuild-include rejects an absolute path and a '..' path"
    fi
    if grep -qxF '/sub/a..b.txt' "$work/rsync.include.lines"; then
      pass "sync_to filelist: .rbuild-include allows a '..' *substring* that isn't its own path component (a..b)"
    else
      fail "sync_to filelist: .rbuild-include wrongly rejected the legitimate name 'sub/a..b.txt': $(cat "$work/rsync.include.lines")"
    fi
    if grep -qF '/./' "$work/rsync.include.lines"; then
      fail "sync_to filelist: .rbuild-include's leading './' wasn't normalised, leaking a literal '/./' pattern: $(cat "$work/rsync.include.lines")"
    else
      pass "sync_to filelist: .rbuild-include's leading './' is normalised, not silently dropped"
    fi
    if grep -qF '.env' "$work/rsync.include.lines" || grep -qxF '/sub/deep/secret.pem' "$work/rsync.include.lines"; then
      fail "sync_to filelist: a nested secret-shaped name leaked into the include list: $(cat "$work/rsync.include.lines")"
    else
      pass "sync_to filelist: a nested .env (two levels deep) and a nested *.pem are excluded at depth"
    fi
    if grep -qF 'ios/build' "$work/rsync.include.lines" || grep -qF '.bundle' "$work/rsync.include.lines"; then
      fail "sync_to filelist: a nested ios/build or .bundle path leaked into the include list: $(cat "$work/rsync.include.lines")"
    else
      pass "sync_to filelist: nested ios/build and .bundle directories are excluded at any depth (glob pathspec), not just at the repo root"
    fi
    if grep -qxF '/to_delete.txt' "$work/rsync.include.lines"; then
      fail "sync_to filelist: a file deleted locally (still in git's index) is still in the include list"
    else
      pass "sync_to filelist: a file deleted locally (still in git's index) is not in the include list"
    fi
  else
    fail "sync_to filelist: stub rsync never saw --include-from (argv: $(cat "$work/rsync.argv" 2>/dev/null))"
  fi

  # --- protect rules (P3 fix): node_modules, log, coverage and .bundle are anchored to the
  #     project root (/node_modules/, /log/, /coverage/, /.bundle/), still on the rsync.argv from
  #     the sync2 call above -------------------------------------------------------------------
  if grep -qxF -- "--filter=P /node_modules/" "$work/rsync.argv" 2>/dev/null &&
     grep -qxF -- "--filter=P /log/" "$work/rsync.argv" 2>/dev/null &&
     grep -qxF -- "--filter=P /coverage/" "$work/rsync.argv" 2>/dev/null &&
     grep -qxF -- "--filter=P /.bundle/" "$work/rsync.argv" 2>/dev/null; then
    pass "sync_to filelist: protect rules anchor node_modules, log, coverage and .bundle to the project root"
  else
    fail "sync_to filelist: an anchored protect rule is missing from rsync argv: $(cat "$work/rsync.argv" 2>/dev/null)"
  fi

  # --- --rsync-path (P3 fix): a gfew* alias still gets the Homebrew override, a non-gfew host
  #     doesn't, and RBUILD_REMOTE_RSYNC overrides the per-host default for any host -----------
  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034 # read via remote.sh's "${SSH[@]}" after sourcing, not by name here
    SSH=("$work/stubs/ssh")
    # shellcheck disable=SC2031
    PATH="$work/stubs:$PATH"
    RBUILD_RSYNC="$work/stubs/rsync"
    export SYNC_TEST_WORK="$work"
    sync_to gfew-build "$repo" sync2b
  )
  if grep -qxF -- '--rsync-path=/opt/homebrew/bin/rsync' "$work/rsync.argv" 2>/dev/null; then
    pass "sync_to --rsync-path: a gfew* alias (gfew-build) still gets the Homebrew rsync override"
  else
    fail "sync_to --rsync-path: gfew* alias didn't get --rsync-path: $(cat "$work/rsync.argv" 2>/dev/null)"
  fi

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034
    SSH=("$work/stubs/ssh")
    # shellcheck disable=SC2031
    PATH="$work/stubs:$PATH"
    RBUILD_RSYNC="$work/stubs/rsync"
    export SYNC_TEST_WORK="$work"
    sync_to coop "$repo" sync2c
  )
  if grep -qF -- '--rsync-path=' "$work/rsync.argv" 2>/dev/null; then
    fail "sync_to --rsync-path: a non-gfew host (coop) wrongly got --rsync-path: $(cat "$work/rsync.argv" 2>/dev/null)"
  else
    pass "sync_to --rsync-path: a non-gfew host (coop) is left to the remote's own rsync on PATH"
  fi

  (
    source "$here/remote.sh"
    # shellcheck disable=SC2034
    SSH=("$work/stubs/ssh")
    # shellcheck disable=SC2031
    PATH="$work/stubs:$PATH"
    RBUILD_RSYNC="$work/stubs/rsync"
    export RBUILD_REMOTE_RSYNC=/custom/rsync SYNC_TEST_WORK="$work"
    sync_to coop "$repo" sync2d
  )
  if grep -qxF -- '--rsync-path=/custom/rsync' "$work/rsync.argv" 2>/dev/null; then
    pass "sync_to --rsync-path: RBUILD_REMOTE_RSYNC overrides the per-host default for any host"
  else
    fail "sync_to --rsync-path: RBUILD_REMOTE_RSYNC override didn't reach rsync argv: $(cat "$work/rsync.argv" 2>/dev/null)"
  fi
}

# --- 11. read_rbuild_include: only a real '..' path component is rejected (an "a..b"-style
#         substring is a legitimate filename and is let through), and a leading './' is normalised
#         rather than silently producing a dead '/./path' entry downstream -----------------------
test_read_rbuild_include_validation() {
  local root="$tmp/rbuild_include_validate" out
  mkdir -p "$root/sub"
  : > "$root/keep.txt"
  : > "$root/sub/a..b.txt"
  : > "$root/sub/keep2.txt"
  : > "$root/escape2" # reachable only via the rejected 'sub/../escape2'
  : > "$(dirname "$root")/escape" # reachable only via the rejected '../escape'
  cat > "$root/.rbuild-include" <<'EOF'
sub/a..b.txt
./sub/keep2.txt
../escape
sub/../escape2
..
EOF
  out=$(read_rbuild_include "$root" | tr '\0' '\n')
  if printf '%s\n' "$out" | grep -qxF 'sub/a..b.txt'; then
    pass "read_rbuild_include: a legitimate 'a..b'-style name (not a '..' path component) is allowed"
  else
    fail "read_rbuild_include: wrongly rejected the legitimate name 'sub/a..b.txt' (got: $out)"
  fi
  if printf '%s\n' "$out" | grep -qxF 'sub/keep2.txt'; then
    pass "read_rbuild_include: a leading './' is normalised to a plain relative path"
  else
    fail "read_rbuild_include: './sub/keep2.txt' didn't normalise to 'sub/keep2.txt' (got: $out)"
  fi
  if printf '%s\n' "$out" | grep -q '\.\./\|/\.\.$'; then
    fail "read_rbuild_include: a real '..' path component (../escape, sub/../escape2, ..) was not rejected (got: $out)"
  else
    pass "read_rbuild_include: a real '..' path component, anywhere in the path, is rejected"
  fi
}

# --- 12. bin/rcargo: a gfew hold pinned to RCARGO_HOST=gfew refuses instead of silently
#         redirecting a macOS-pinned run to coop (Linux) -----------------------------------------
test_rcargo_hold_gfew() {
  local work="$tmp/hold_gfew" rcargo="$here/../rcargo" out err st
  mkdir -p "$work/home/.local/state/rcargo"
  echo "$(($(date +%s) + 3600))" > "$work/home/.local/state/rcargo/hold-gfew"

  out=$(HOME="$work/home" RCARGO_HOST=gfew "$rcargo" --hosts 2>"$work/err1")
  st=$?
  err=$(cat "$work/err1")
  if [ "$st" -ne 0 ] && [ -z "$out" ] && printf '%s' "$err" | grep -q 'refusing'; then
    pass "rcargo: gfew held + RCARGO_HOST=gfew refuses instead of silently using coop"
  else
    fail "rcargo: gfew held + RCARGO_HOST=gfew: expected a refusal, got exit=$st out=[$out] err=[$err]"
  fi

  out=$(HOME="$work/home" RCARGO_HOST=gfew RCARGO_HOLD_FALLBACK=1 "$rcargo" --hosts 2>"$work/err2")
  st=$?
  err=$(cat "$work/err2")
  if [ "$st" -eq 0 ] && [ "$out" = coop ]; then
    pass "rcargo: RCARGO_HOLD_FALLBACK=1 still falls back to coop"
  else
    fail "rcargo: RCARGO_HOLD_FALLBACK=1: expected coop, got exit=$st out=[$out] err=[$err]"
  fi

  out=$(HOME="$work/home" RCARGO_HOST=coop "$rcargo" --hosts 2>"$work/err3")
  st=$?
  if [ "$st" -eq 0 ] && [ "$out" = coop ]; then
    pass "rcargo: a gfew hold with RCARGO_HOST=coop (not pinned to gfew) is unaffected"
  else
    fail "rcargo: RCARGO_HOST=coop during a gfew hold: expected coop, got exit=$st out=[$out]"
  fi

  out=$(HOME="$work/home" "$rcargo" --hosts 2>"$work/err4")
  st=$?
  if [ "$st" -eq 0 ] && [ "$out" = coop ]; then
    pass "rcargo: an unpinned run during a gfew hold still just uses coop"
  else
    fail "rcargo: unpinned run during a gfew hold: expected coop, got exit=$st out=[$out]"
  fi

  out=$(HOME="$work/home" RBUILD_ORDER="coop gfew" "$rcargo" --hosts 2>&1)
  st=$?
  if [ "$st" -eq 0 ] && [ "$out" = coop ]; then
    pass "rcargo: a gfew hold wins over RBUILD_ORDER"
  else
    fail "rcargo: RBUILD_ORDER during a gfew hold: expected coop, got exit=$st out=[$out]"
  fi
}

# --- 13. bin/rcargo: RBUILD_ORDER sets the remote order; the default stays gfew, then coop --------
test_rcargo_order() {
  local home="$tmp/order_home" rcargo="$here/../rcargo" case_ order want out st
  mkdir -p "$home"
  for case_ in '=gfew coop' 'coop gfew=coop gfew' 'gfew coop=gfew coop' 'coop=coop' 'coop coop gfew=coop gfew'; do
    order=${case_%%=*} want=${case_#*=}
    out=$(HOME="$home" RBUILD_ORDER="$order" "$rcargo" --hosts 2>&1 | tr '\n' ' ')
    if [ "$out" = "$want " ]; then
      pass "rcargo: RBUILD_ORDER='$order' gives $want"
    else
      fail "rcargo: RBUILD_ORDER='$order': expected [$want], got [$out]"
    fi
  done
  for order in 'coop local' 'coop,gfew' '*' ' '; do
    out=$(HOME="$home" RBUILD_ORDER="$order" "$rcargo" --hosts 2>/dev/null)
    st=$?
    if [ "$st" -eq 2 ] && [ -z "$out" ]; then
      pass "rcargo: RBUILD_ORDER='$order' is refused"
    else
      fail "rcargo: RBUILD_ORDER='$order': expected exit 2, got exit=$st out=[$out]"
    fi
  done
}

echo "quoting (bin/rcargo, bin/rtest: two shell levels)"
test_quoting
echo "0-runs condition (bin/rtest: a normal failure must reach the failed-class rerun)"
test_rtest_normal_failure_reruns
echo "absolute path (bin/rtest: \$root/bin/test must be sent as bin/test)"
test_rtest_absolute_path
echo "space filenames (bin/rtest: a spaced path isn't word-split on rerun)"
test_rtest_space_filenames
echo "signals (bin/rbuild/remote.sh: Ctrl-C/TERM during a held slot)"
test_signals
echo "take_slot race (bin/rbuild/remote.sh: concurrent lock acquisition)"
test_take_slot_race
echo "stale reap (bin/rbuild/remote.sh: a dead-pid lock reaped by racers)"
test_stale_reap
echo "prune_remote (bin/rbuild/remote.sh: age + free-space floor)"
test_prune_remote
echo "prune_remote edge cases (bin/rbuild/remote.sh: 0-day/0-GB no-op, oldest-first, leading-zero days, symlinks)"
test_prune_remote_edge_cases
echo "sync_to delete (bin/rbuild/remote.sh: a deleted/renamed file and a pre-existing excluded file both vanish on sync)"
test_sync_to_delete
echo "sync_to protect (bin/rbuild/remote.sh: rust/target, cc-tmp, tmp and the marker survive --delete-excluded; a stale file still goes)"
test_sync_to_protect
echo "sync_to protect fallback (bin/rbuild/remote.sh: the no-.git plain-tree-copy branch protects rust/target too)"
test_sync_to_protect_fallback
echo "sync_to escaping (bin/rbuild/remote.sh: wildcard-named files shipped by exact name, a gitignored sibling isn't, a newline-named file survives)"
test_sync_to_escaping
echo "sync_to filelist (bin/rbuild/remote.sh: name-based excludes at any depth, a deleted file, .rbuild-include)"
test_sync_to_filelist
echo "read_rbuild_include validation (bin/rbuild/remote.sh: a '..' path component is rejected, 'a..b' and './x' are not)"
test_read_rbuild_include_validation
echo "to_nextest (bin/rcargo: test -p runs as nextest only when every argument maps)"
test_to_nextest
echo "rcargo hold-gfew (bin/rcargo: RCARGO_HOST=gfew refuses during a hold instead of silently using coop)"
test_rcargo_hold_gfew
echo "rcargo order (bin/rcargo: RBUILD_ORDER sets the remote order, default gfew then coop)"
test_rcargo_order

if [ "$fails" -eq 0 ]; then
  echo "all checks passed (${sh_under_test}: $("$sh_under_test" -c 'echo "$BASH_VERSION"'))"
else
  echo "$fails check(s) failed (${sh_under_test})" >&2
  exit 1
fi
if [ -z "${RBUILD_TEST_BASH:-}" ] && [ -x /bin/bash ] &&
  [ "$(/bin/bash -c 'echo "$BASH_VERSION"')" != "$(bash -c 'echo "$BASH_VERSION"')" ]; then
  echo
  echo "again under /bin/bash (macOS ships 3.2: no mapfile, no empty \"\${a[@]}\" under set -u)"
  RBUILD_TEST_BASH=/bin/bash exec /bin/bash "$0" "$@"
fi
