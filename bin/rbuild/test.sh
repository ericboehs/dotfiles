#!/bin/bash
# Lightweight, network-free regression tests for the P1s found in the nightly review of
# bin/rcargo, bin/rtest and bin/rbuild/remote.sh:
#   1. an argument containing ' and $(...) must survive two nested shells (ssh's login shell,
#      then $SHELL -lc) intact, with nothing extra executed.
#   2. Ctrl-C/TERM during a held slot must exit 130/143, not fall through to more work.
#   3. two concurrent take_slot callers must never both hold the same lock dir.
# None of this touches a real host or the real $LOCKS cache (every test overrides LOCKS to a
# throwaway tmp dir after sourcing remote.sh, which hardcodes it on source).
set -uo pipefail

here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
# shellcheck source=bin/rbuild/remote.sh
source "$here/remote.sh"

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
  SHELL="$work/shell_stub" PATH="$work:$PATH" bash -c "$cmd" >"$out" 2>"$err"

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

# --- 2. Ctrl-C / TERM exit 130/143, no fall-through -------------------------------------------
test_signals() {
  local work="$tmp/signals" sig want rc out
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
    timeout --preserve-status --signal="$sig" 1 "$work/harness.sh" >"$out" 2>&1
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

echo "quoting (bin/rcargo, bin/rtest: two shell levels)"
test_quoting
echo "signals (bin/rbuild/remote.sh: Ctrl-C/TERM during a held slot)"
test_signals
echo "take_slot race (bin/rbuild/remote.sh: concurrent lock acquisition)"
test_take_slot_race

if [ "$fails" -eq 0 ]; then
  echo "all checks passed"
else
  echo "$fails check(s) failed" >&2
  exit 1
fi
