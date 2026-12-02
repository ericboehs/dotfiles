# Sourced by rcargo and rtest. Picks a build host with a free slot and syncs the worktree there.
#   gfew: 2 slots (M5 Pro, 18 cores; no Ruby bundle) — cargo only. Needs on gfew: `brew install
#     cmake`, ~/bin/cmake-serial (copy of this repo's bin/cmake-serial), and ~/.cache/botsun-bundle
#     and ~/.cache/botsun-neutral-bundle copied over from e14.
#   coop: 1 slot (i5, 12 threads; has Botsun's Ruby bundle) — cargo, Ruby tests, contract replay
#   local: e14, through `heavy` (its own slots)
# A slot is a lock dir $LOCKS/<host>.<n> holding the owner's pid; a dead pid's lock is stale.
case "$(uname)" in
  Darwin) LOCKS=$HOME/Library/Caches/rbuild/locks ;;
  *) LOCKS=${XDG_CACHE_HOME:-$HOME/.cache}/rbuild/locks ;;
esac
SSH=(ssh -o ClearAllForwardings=yes -o ConnectTimeout=5 -o BatchMode=yes)
mkdir -p "$LOCKS"

# coop gets a second slot while gfew is unreachable (GFEW_DOWN, set by pick_host when it finds gfew down).
slots_for() { case $1 in gfew) echo 2 ;; coop) echo "${GFEW_DOWN:+2}" | grep . || echo 1 ;; *) echo 0 ;; esac; }

take_slot() {
  local host=$1 n
  for n in $(seq 1 "$(slots_for "$host")"); do
    local d="$LOCKS/$host.$n"
    if [ -d "$d" ] && ! kill -0 "$(cat "$d/pid" 2>/dev/null)" 2>/dev/null; then rm -rf "$d"; fi
    if mkdir "$d" 2>/dev/null; then
      echo $$ > "$d/pid"
      HELD=$d
      # EXIT alone isn't enough: without explicit INT/TERM/HUP handlers, bash runs the EXIT trap
      # after a Ctrl-C/kill and then keeps going (rcargo/rtest's own code after the ssh call reads
      # the interrupted run's empty/partial output and can fall through to a full local rerun).
      # $out is rcargo/rtest's own mktemp scratch file; clean it up here too so a kill mid-run
      # doesn't leave it behind.
      trap 'rm -rf "$HELD"; rm -f "${out:-}"' EXIT
      trap 'exit 130' INT
      trap 'exit 143' TERM
      trap 'exit 129' HUP
      return 0
    fi
  done
  return 1
}

# shell_lc CMD...: an `-lc ...` argument pair for `$SHELL`, safe to splice into a remote command
# string as `\$SHELL $(shell_lc CMD...)` (the caller keeps writing a literal, escaped `\$SHELL` so
# it survives local expansion and reaches the remote login shell as plain text; see rcargo/rtest).
# `printf %q` only promises safety for the *one* shell that reads its output, but CMD passes
# through two: ssh's login shell first (which hands this whole string to `$SHELL -lc` as one arg),
# then `$SHELL -lc` itself. A `'` or newline in CMD would close a quoted '...$args...' one shell
# level too early; quoting the whole inner command once more, as its own %q token, makes the login
# shell pass it through untouched so only `$SHELL -lc` ever interprets it. See bin/rbuild/test.sh.
shell_lc() {
  local inner
  inner=$(printf '%q ' "$@")
  printf -- '-lc %q' "$inner"
}

reachable() { "${SSH[@]}" "$1" true 2>/dev/null; }

# pick_host CANDIDATES...: sets HOST to the first reachable host with a free slot (holding it in
# HELD until exit), else "local". Not for $(...): the slot's trap would fire when the subshell ends.
pick_host() {
  local h
  HOST=local
  for h in "$@"; do
    [ "$h" = local ] && return
    if take_slot "$h"; then
      if reachable "$h"; then HOST=$h; return; fi
      [ "$h" = gfew ] && GFEW_DOWN=1
      rm -rf "$HELD"; HELD=
    fi
  done
}

# wait_remote CANDIDATES...: like pick_host but never "local": waits for a remote slot (lanes set
# RBUILD_REMOTE_ONLY=1 so their cargo never lands on e14). Gives up after RBUILD_WAIT seconds
# (default 3600) with HOST=none.
wait_remote() {
  local deadline=$(( $(date +%s) + ${RBUILD_WAIT:-3600} )) said=
  while :; do
    pick_host "$@"
    [ "$HOST" != local ] && return
    [ "$(date +%s)" -ge "$deadline" ] && { HOST=none; return; }
    [ -n "$said" ] || { echo "rbuild: no free slot on $* (remote only); waiting" >&2; said=1; }
    sleep 20
  done
}

# remote_only: true when this run must not fall back to e14.
remote_only() { [ -n "${RBUILD_REMOTE_ONLY:-}" ]; }

sync_to() {
  local host=$1 root=$2 name=$3
  "${SSH[@]}" "$host" "mkdir -p tmp/rcargo/$name" || return 1
  rsync -e "${SSH[*]}" -a --delete --exclude target --exclude .git --exclude tmp --exclude node_modules --exclude ios/build \
    --exclude .bundle "$root/" "$host:tmp/rcargo/$name/"
}

# The env a remote command starts with: lane cargo settings, the host's native-build fixes, Ruby's bundle.
remote_env() {
  local host=$1 pass="" v
  for v in CONTRACT_FRONT CONTRACT_STRICT COMMENT_BUDGET_BASE TESTOPTS; do
    [ -n "${!v:-}" ] && pass="$pass $v=$(printf '%q' "${!v}")"
  done
  local common="ulimit -n 10240 2>/dev/null; export CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=line-tables-only CARGO_PROFILE_TEST_DEBUG=line-tables-only$pass;"
  case $host in
    gfew) echo "$common export CMAKE=\$HOME/bin/cmake-serial BUNDLE_PATH=\$HOME/.cache/botsun-bundle;" ;;
    # coop's system /tmp is a small tmpfs shared with Botsun's live services (canvas renders,
    # contract replays) and regularly fills up; cc/cmake's TryCompile scratch files then die with
    # "No space left on device" even though the espeak-rs-sys build itself is fine. TMPDIR on the
    # real disk (under this worktree's own tmp/, which sync_to's --exclude tmp leaves alone) routes
    # around that without touching /tmp.
    coop) echo "$common mkdir -p \$HOME/tmp/rcargo/$name/cc-tmp; export TMPDIR=\$HOME/tmp/rcargo/$name/cc-tmp PATH=\$HOME/.local/opt/cmake/bin:\$PATH CMAKE=\$HOME/bin/cmake-serial CMAKE_BUILD_PARALLEL_LEVEL=1 LIBCLANG_PATH=\$HOME/tmp/spikes/voice-s3/clang-venv/lib/python3.14/site-packages/clang/native BINDGEN_EXTRA_CLANG_ARGS=-I/usr/lib/gcc/x86_64-linux-gnu/14/include BUNDLE_PATH=\$HOME/Code/github.com/ericboehs/botsun/.bundle/bundle;" ;;
  esac
}
