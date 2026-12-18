# Sourced by rcargo and rtest. Picks a build host with a free slot and syncs the worktree there.
#   gfew: 2 slots (M5 Pro, 18 cores; no Ruby bundle) — cargo only. Needs on gfew: `brew install
#     cmake`, ~/bin/cmake-serial (copy of this repo's bin/cmake-serial), and ~/.cache/botsun-bundle
#     and ~/.cache/botsun-neutral-bundle copied over from e14.
#   coop: 1 slot (i5, 12 threads; has Botsun's Ruby bundle) — cargo, Ruby tests, contract replay
#   local: e14, through `heavy` (its own slots)
# A slot is a lock dir $LOCKS/<host>.<n> holding the owner's pid; a dead pid's lock is stale.
# Both are otherwise ordinary (unprefixed) shell vars that take_slot/pick_host set as they run;
# clearing any inherited value here means a stray HELD=/something in the calling environment can
# never make a later "rm -rf \"\$HELD\"" delete something this script never locked.
unset GFEW_DOWN HELD log_tool
case "$(uname)" in
  Darwin) LOCKS=$HOME/Library/Caches/rbuild/locks ;;
  *) LOCKS=${XDG_CACHE_HOME:-$HOME/.cache}/rbuild/locks ;;
esac
# ServerAlive*: without these, a sleeping gfew or a dropped network leaves ssh hanging instead of
# erroring out, holding the slot forever (the remote cargo/test process, now orphaned, keeps
# running too — reaping that is a separate, not-cheap problem).
# ClearAllForwardings doesn't cover agent forwarding or SendEnv. -a is belt-and-suspenders with
# ForwardAgent=no (same effect, different spelling); SendEnv=-* clears any SendEnv patterns a
# host's own ssh_config set (e.g. distro defaults forwarding LANG/LC_*) before this repo's env
# ever reaches remote_env's allowlist. Confirmed `ssh -G` accepts the option on this OpenSSH
# (10.5p1) without a config error; it's a no-op, not a parse failure, on hosts with nothing to
# clear.
SSH=(ssh -a -o ForwardAgent=no -o 'SendEnv=-*' -o ClearAllForwardings=yes -o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
mkdir -p "$LOCKS"

# Use bash 3.2's SECONDS for elapsed time. Close the active phase even on early exit.
log_phase() {
  local now=$SECONDS
  case $phase in
    wait) wait_s=$((wait_s + now - phase_start)) ;;
    sync) sync_s=$((sync_s + now - phase_start)) ;;
    run) run_s=$((run_s + now - phase_start)) ;;
    rerun) rerun_local_s=$((rerun_local_s + now - phase_start)) ;;
  esac
  phase=${1:-} phase_start=$now
}

log_start() {
  log_tool=$1; shift
  log_start_s=$SECONDS log_time=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
  phase='' wait_s=0 sync_s=0 run_s=0 rerun_local_s=0 reruns=0
  host=none slot='' root='' out=''
  log_args=("$@")
  trap 'log_finish "$?" 2>/dev/null || :' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

log_finish() {
  local status=$1 line dir=$HOME/.local/state
  log_phase
  local total=$((SECONDS - log_start_s))
  [ -z "${HELD:-}" ] || rm -rf "$HELD"
  [ -z "$out" ] || rm -f "$out"
  umask 077
  mkdir -p "$dir" || return
  # Keep raw arguments off the logger's command line. Empty arrays trip nounset on bash 3.2.
  line=$(printf '%s\0' ${log_args[@]+"${log_args[@]}"} | ruby --disable-gems "$here/log.rb" \
    "$log_time" "$log_tool" "${root##*/}" "$host" "$slot" "$wait_s" "$sync_s" "$run_s" \
    "$total" "$status" "$$" "${PI_SUBAGENT_TITLE:-}" "$rerun_local_s" "$reruns") || return
  printf '%s\n' "$line" >> "$dir/rbuild.jsonl"
}

# coop gets a second slot while gfew is unreachable (GFEW_DOWN, set by pick_host when it finds gfew down).
slots_for() { case $1 in gfew) echo 2 ;; coop) echo "${GFEW_DOWN:+2}" | grep . || echo 1 ;; *) echo 0 ;; esac; }

# lock_stale DIR: true if DIR's holder is provably gone. A missing pid file means either a holder
# that's mid-mkdir, about to write it (not stale), or one that crashed between mkdir and the
# write (stale) — only the dir's age can tell those apart, so a pid-less dir is stale only once
# it's 10+s old.
lock_stale() {
  local d=$1 pid mtime
  pid=$(cat "$d/pid" 2>/dev/null)
  if [ -n "$pid" ]; then
    ! kill -0 "$pid" 2>/dev/null
    return
  fi
  # stat -f/-c by uname, not a `||` fallback: on a Linux origin, GNU stat rejects the BSD -f %m
  # flag and prints its own usage/error text, which the `||`-appended `stat -c %Y` output then
  # turns into a multi-line $mtime — the arithmetic below aborts the whole script on that.
  case "$(uname)" in
    Darwin) mtime=$(stat -f %m "$d" 2>/dev/null) ;;
    *) mtime=$(stat -c %Y "$d" 2>/dev/null) ;;
  esac
  [ -n "$mtime" ] || return 1
  [ "$(( $(date +%s) - mtime ))" -ge 10 ]
}

take_slot() {
  # Not `for n in $(seq 1 "$(slots_for "$host")")`: macOS's seq counts *down* for a backwards
  # range, so `seq 1 0` (an unknown host, slots_for returns 0) prints "1 0" instead of nothing —
  # take_slot would then happily lock and use a host that isn't supposed to have any slots.
  local host=$1 n=1 max
  max=$(slots_for "$host")
  while [ "$n" -le "$max" ]; do
    local d="$LOCKS/$host.$n"
    # mkdir "$d.reap" serializes reaping a given slot: only one process at a time can be mid-mv
    # here. Without it, a second process (C) can judge the same old lock stale, then — after a
    # first process (A) has already reaped it and recreated $d as its own live lock — do its own
    # "mv $d $d.stale.C", moving A's brand-new lock out from under it; A's own pid write then
    # either silently fails or writes into a dir nobody else can see, and C's move-back can land
    # inside a third process's dir or restore a pid-less dir that later misreads as stale.
    if [ -d "$d" ] && lock_stale "$d" && mkdir "$d.reap" 2>/dev/null; then
      # Reap by renaming first: rename(2) is atomic, so of two processes racing here, only one's
      # "mv $d ..." can find $d still there to move — the loser's mv fails and it just moves on to
      # mkdir below, never deleting a lock the winner (or a third process) just created. Re-check
      # staleness on the renamed copy in case its holder wrote a pid between our check and the mv;
      # if so, move it back rather than delete a live lock.
      if mv "$d" "$d.stale.$$" 2>/dev/null; then
        if lock_stale "$d.stale.$$"; then
          rm -rf "$d.stale.$$"
        else
          mv "$d.stale.$$" "$d" 2>/dev/null || rm -rf "$d.stale.$$"
        fi
      fi
      rmdir "$d.reap" 2>/dev/null
    fi
    # Bash's for-loop over seq's output is gone; advance n ourselves at the bottom of the loop.
    if mkdir "$d" 2>/dev/null; then
      # Write-then-rename, not a direct `echo $$ > "$d/pid"`: a concurrent take_slot's lock_stale
      # check above must never see a half-written pid file and conclude (wrongly, via kill -0 "")
      # that our brand-new lock is dead. A hard condition, not best-effort, with a re-check of the
      # written pid: if another process's reap moved this dir away and moved something else back
      # before our write landed, this lock isn't ours to hold — drop it and keep looking, rather
      # than return success with HELD pointing at a slot we don't actually own.
      printf '%s\n' "$$" > "$d/pid.$$" && mv "$d/pid.$$" "$d/pid" && [ "$(cat "$d/pid" 2>/dev/null)" = "$$" ] \
        || { rm -rf "$d"; n=$((n + 1)); continue; }
      HELD=$d
      # Wrappers already installed cleanup before host selection. Standalone callers still need it.
      [ -z "${log_tool:-}" ] || return 0
      # EXIT alone isn't enough: without explicit INT/TERM/HUP handlers, bash runs the EXIT trap
      # after a Ctrl-C/kill and then keeps going (rcargo/rtest's own code after the ssh call reads
      # the interrupted run's empty/partial output and can fall through to a full local rerun).
      # $out is rcargo/rtest's own mktemp scratch file; clean it up here too so a kill mid-run
      # doesn't leave it behind.
      # shellcheck disable=SC2154 # $out is rcargo/rtest's own global, set after take_slot returns
      trap 'rm -rf "$HELD"; rm -f "${out:-}"' EXIT
      trap 'exit 130' INT
      trap 'exit 143' TERM
      trap 'exit 129' HUP
      return 0
    fi
    n=$((n + 1))
  done
  return 1
}

# quote_lc SCRIPT: an `-lc ...` argument pair for `$SHELL`, safe to splice into a remote command
# string as `\$SHELL $(quote_lc SCRIPT)` (the caller keeps writing a literal, escaped `\$SHELL` so
# it survives local expansion and reaches the remote login shell as plain text; see rcargo/rtest).
# `printf %q` only promises safety for the *one* shell that reads its output, but SCRIPT passes
# through two: ssh's login shell first (which hands this whole string to `$SHELL -lc` as one arg),
# then `$SHELL -lc` itself. A `'` or newline in SCRIPT would close a quoted '...' one shell level
# too early; quoting SCRIPT once more here, as its own %q token, makes the login shell pass it
# through untouched so only `$SHELL -lc` ever interprets it. See bin/rbuild/test.sh.
quote_lc() { printf -- '-lc %q' "$1"; }

# shell_lc CMD...: quote_lc for an argv instead of an already-built script string, used when
# there's no shell syntax (exports, &&, ;) to preserve — just a command and its args.
shell_lc() {
  local inner
  inner=$(printf '%q ' "$@")
  quote_lc "$inner"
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
      if reachable "$h"; then HOST=$h; slot=${HELD##*.}; return; fi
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

# name_ok NAME: true if NAME (the worktree dir basename) is safe to splice, unquoted, into a
# remote path (sync_to's ssh/rsync args, remote_env's coop TMPDIR). Callers still quote it too
# (defence in depth), but this is what stops a worktree dir with a space or shell metacharacter
# in its name from landing outside tmp/rcargo or splitting an rsync/ssh argument.
name_ok() { case $1 in '') return 1 ;; *[!A-Za-z0-9._-]*) return 1 ;; *) return 0 ;; esac; }

# rbuild_name_excluded PATH: true if PATH (relative, no leading ./) matches one of sync_to's
# name-based exclusions (the same secrets/build-junk this script keeps off the remote at any
# depth) -- used so a project's own .rbuild-include can't smuggle one of these back onto the list.
rbuild_name_excluded() {
  case $1 in
    *.pem | *.key) return 0 ;;
  esac
  case "/$1/" in
    */target/* | */node_modules/* | */tmp/* | */.wrangler/*) return 0 ;;
  esac
  case ${1##*/} in
    .env* | .dev.vars | .wrangler) return 0 ;;
  esac
  return 1
}

# read_rbuild_include ROOT: NUL-prints each line of ROOT/.rbuild-include that names an existing
# plain relative path under ROOT (no leading '/', no '..' *path component* -- 'a..b' is a legal
# filename and is let through; only an actual '..' segment, anywhere in the path, is rejected --
# not itself one of sync_to's name-based exclusions). A leading './' is stripped first: left in
# place, '-f'/'-e' still resolve it against $root just fine, but the include list we build from it
# later always prints paths as '/path', so an unstripped './x' would be written as the never-
# matching '/./x' and silently vanish from what rsync actually ships. '#' starts a comment (rest
# of the line, inline or whole-line); blank lines are skipped. Lets a project list specific
# gitignored-but-required files (botsun's web/public/render/vendor/mermaid.js, read by a test that
# silently skips without it -- see the nightly review) without this script having to special-case
# that project's build output by name.
read_rbuild_include() {
  local root=$1 line
  [ -f "$root/.rbuild-include" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue
    case $line in
      ./*) line=${line#./} ;;
    esac
    [ -n "$line" ] || continue
    case $line in
      /*) continue ;;
    esac
    case "/$line/" in
      */../*) continue ;;
    esac
    rbuild_name_excluded "$line" && continue
    [ -f "$root/$line" ] || continue
    printf '%s\0' "$line"
  done < "$root/.rbuild-include"
}

# rsync_pattern_escape STR: sets $RSYNC_ESCAPED to STR with the characters rsync's include/exclude
# patterns treat as wildcards (\, *, ?, [) backslash-escaped, so a literal filename like 'x[1].txt'
# or 'f*' is matched by name instead of as a glob -- without this, '[1]' is a one-character bracket
# class (so the pattern silently stops matching the real file) and a bare '*'/'?' matches more than
# the one path it came from (an include pattern for tracked 'f*' then also pulls in a sibling 'fz'
# that was never in the list at all, gitignored secrets included). The backslash itself is only
# escaped when STR also contains one of *, ? or [ : rsync only treats a pattern as a wildcard (and
# so only ever looks at a backslash as an escape character within it) once one of those three
# shows up, so a plain 'a\b.txt' with none of them is compared to the filesystem literally -- an
# escaped 'a\\b.txt' would instead be read as looking for the file 'a\b.txt', which doesn't
# exist, and the real one would never match. When escaping does apply, backslash is escaped first
# so escaping the others doesn't double up on a backslash this step itself just inserted. Sets a
# global instead of `printf`-ing a return value through $(...): a path ending in a literal newline
# (rbuild_include_list below writes with --from0, which is NUL- not newline-terminated, precisely
# so such a path survives intact) would have that trailing newline silently stripped by command
# substitution.
rsync_pattern_escape() {
  local s=$1
  case $s in
    *'*'* | *'?'* | *'['*)
      s=${s//\\/\\\\}
      s=${s//\*/\\*}
      s=${s//\?/\\?}
      s=${s//\[/\\[}
      ;;
  esac
  RSYNC_ESCAPED=$s
}

# rbuild_include_list ROOT FILELIST OUT: reads NUL-separated relative paths from FILELIST (git
# ls-files -z output, plus read_rbuild_include's lines) and writes NUL-terminated rsync
# --include-from patterns (for use with --from0) to OUT: each existing path's parent directories
# (as "/dir/", so rsync's recursion is allowed to reach it) and then the path itself (as "/path"),
# each pattern escaped by rsync_pattern_escape. NUL (not newline) termination matters here for the
# same reason -z/-d '' is used everywhere else in this file: a tracked path containing a literal
# newline would otherwise split across two lines in OUT, corrupting both that pattern and the one
# after it. A path that doesn't exist under ROOT (git still has it in the index after an unstaged
# local delete or rename -- the old code's reason for rsync's --ignore-missing-args) is skipped
# outright: real rsync traversal would just never find it in the source tree anyway, but leaving
# it out keeps this list (and what it's tested against) an honest match for what actually gets
# synced.
# Used with `rsync -a --delete --delete-excluded --include-from=OUT --from0 --exclude='*'`, which
# -- unlike --files-from -- actually deletes destination entries that no longer match: a file
# deleted or renamed locally, or a name this script excludes (.env*, *.pem, an old project's
# .wrangler/ shipped before this filtering existed) that still exists on the remote host from an
# earlier sync, is removed on the next sync instead of lingering under ~/tmp/rcargo forever.
# Verified with a local-to-local rsync in /tmp (no network-free dry-run covers --delete-excluded
# against a real second tree): sync, then delete a source file and also plant an excluded-only
# file straight in the destination, re-sync -> both gone from the dest, a file that stays in the
# list is kept. Remote-only build state (rust/target, cc-tmp, tmp, the .rbuild-active marker --
# see sync_to's --filter='P ...' rules) survives the same --delete-excluded because those rules
# are matched, and protect the entry, before this include list is ever consulted.
rbuild_include_list() {
  local root=$1 filelist=$2 out=$3 path rest seg prefix
  : > "$out"
  while IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    [ -e "$root/$path" ] || continue
    rest=$path prefix=
    while [ "${rest#*/}" != "$rest" ]; do
      seg=${rest%%/*}
      prefix=${prefix:+$prefix/}$seg
      rsync_pattern_escape "$prefix"
      printf '/%s/\0' "$RSYNC_ESCAPED" >> "$out"
      rest=${rest#*/}
    done
    rsync_pattern_escape "$path"
    printf '/%s\0' "$RSYNC_ESCAPED" >> "$out"
  done < "$filelist"
}

sync_to() {
  local host=$1 root=$2 name=$3 filelist include_list rc RSYNC rsync_version
  name_ok "$name" || { echo "rbuild: refusing to sync: worktree dir name '$name' isn't safe for a remote path" >&2; return 1; }
  # RBUILD_RSYNC picks the client explicitly (also how bin/rbuild/test.sh points this at a stub);
  # otherwise prefer Homebrew's rsync over whatever plain `rsync` resolves to on PATH -- macOS
  # ships /usr/bin/rsync as openrsync, a BSD rewrite that only claims protocol 29 ("2.6.9
  # compatible") and lacks --from0 and --filter, both required below. Fail fast, with one line on
  # stderr, rather than let a 2.6.9-compatible client silently ignore the 'P' protect rules or
  # choke on --from0 -- either shows up later only as a confusing partial sync or a wiped remote
  # build cache.
  RSYNC=${RBUILD_RSYNC:-}
  if [ -z "$RSYNC" ]; then
    if [ -x /opt/homebrew/bin/rsync ]; then
      RSYNC=/opt/homebrew/bin/rsync
    else
      RSYNC=rsync
    fi
  fi
  rsync_version=$("$RSYNC" --version 2>&1)
  case $rsync_version in
    *'version 3.'*) ;;
    *)
      echo "rbuild: rsync client '$RSYNC' is not rsync 3.x (got: $(printf '%s' "$rsync_version" | head -1)); set RBUILD_RSYNC=/path/to/rsync-3.x" >&2
      return 1
      ;;
  esac
  # The remote end must be rsync 3.x too: macOS's /usr/bin/rsync is openrsync, which rejects the
  # protect rules and --from0 ("security violation: zero-length pathname"). gfew runs Homebrew's;
  # RBUILD_REMOTE_RSYNC overrides it for any host. Matched as gfew* (not a literal == gfew) so an
  # alias like gfew.local or a Tailscale name still gets the override instead of silently falling
  # back to whatever openrsync/rsync the login shell's PATH resolves on the real box named gfew.
  local remote_rsync_path=
  if [ -n "${RBUILD_REMOTE_RSYNC:-}" ]; then
    remote_rsync_path=$RBUILD_REMOTE_RSYNC
  else
    case $host in
      gfew*) remote_rsync_path=/opt/homebrew/bin/rsync ;;
    esac
  fi
  local remote_rsync=()
  [ -n "$remote_rsync_path" ] && remote_rsync=(--rsync-path="$remote_rsync_path")
  # One-time-per-host probe of the actual remote rsync binary (plain "rsync" on the login shell's
  # PATH when neither RBUILD_REMOTE_RSYNC nor the gfew* default applies -- coop's is GNU 3.x per
  # the comment above, but nothing here has ever checked that). Without this, a remote openrsync
  # only ever shows up later as a cryptic "security violation: zero-length pathname" or a silently
  # ignored protect rule; probing once up front turns that into one clear line. Guarded by
  # RBUILD_RSYNC_PROBED (a space-separated list, not an associative array -- bash 3.2 has none) so
  # a caller that invokes sync_to more than once for the same host in one process -- none do today
  # -- pays the ssh round trip only the first time.
  case " ${RBUILD_RSYNC_PROBED:-} " in
    *" $host "*) ;;
    *)
      local remote_rsync_bin=${remote_rsync_path:-rsync} remote_rsync_version
      remote_rsync_version=$("${SSH[@]}" "$host" "$(printf '%q' "$remote_rsync_bin") --version" 2>&1)
      case $remote_rsync_version in
        *'version 3.'*) ;;
        *)
          echo "rbuild: remote rsync on $host ('$remote_rsync_bin') is not rsync 3.x (got: $(printf '%s' "$remote_rsync_version" | head -1)); set RBUILD_REMOTE_RSYNC=/path/to/rsync-3.x on $host" >&2
          return 1
          ;;
      esac
      RBUILD_RSYNC_PROBED="${RBUILD_RSYNC_PROBED:-} $host"
      ;;
  esac
  "${SSH[@]}" "$host" "mkdir -p \"tmp/rcargo/$name\"" || return 1
  # git ls-files lists a submodule as a single gitlink path, not its contents; without
  # --recurse-submodules (which only works with -c, not -o) rsync then creates an empty dir on the
  # remote host instead of shipping what's inside. Warn rather than silently ship an empty tree.
  [ -f "$root/.gitmodules" ] &&
    echo "rbuild: $root has submodules; sync_to does not sync submodule contents (see bin/rbuild/remote.sh sync_to)" >&2
  # Prefer sending exactly what git tracks, plus untracked-but-not-ignored files: a project's own
  # .gitignore (target/, node_modules/, its own secrets) then keeps that off the remote host
  # without this script guessing every secret-shaped filename a project might add later. The
  # ':(exclude,glob)**/...' pathspecs are a second net for the handful of secret-shaped names worth
  # excluding even if a project forgot to gitignore them, applied at any depth (a plain ':!.env*'
  # only matches the repo root -- 'relay/.env' would pass straight through); '**/' matches zero or
  # more directories, so it still catches a root-level hit too.
  # Falls back to a plain tree copy (with the same names as rsync --exclude flags, since there's
  # no file list to filter them out of) if git can't produce a list here (no .git, e.g.); rsync's
  # own --exclude is not anchored to the root by default, so that one *does* already apply at any
  # depth without the glob pathspec dance.
  #
  # protect_filters: rsync 'P' (protect) filter rules, read before --include-from/--exclude in
  # both rsync calls below. --delete-excluded deletes, on the remote side, anything that doesn't
  # match what's being sent -- which, with no CARGO_TARGET_DIR set anywhere, includes rust/target/
  # (cargo builds straight into the synced tree; see rcargo and cargo-env.sh), coop's cc-tmp/ (its
  # TMPDIR, set by remote_env), this worktree's own tmp/ (remote_env routes coop's TMPDIR under it;
  # botsun's own Ruby tests also write log/ and coverage/ here), a project's node_modules/, the iOS
  # and Bundler build output this script otherwise excludes from what it *sends*, and the
  # .rbuild-active marker sync_to itself touches below (prune_remote reads its mtime on the next
  # run). A protect rule only stops --delete-excluded from removing a *destination* entry that
  # isn't in the include list; it never adds that entry to what's sent, so none of this state ever
  # leaves the remote host. Order matters: a 'P' rule has to be read before the include/exclude
  # rule it's meant to outrank, which is why these come first in both rsync invocations.
  # 'P log/' and 'P coverage/' are anchored ('/log/', '/coverage/'): unanchored, they'd protect
  # (from --delete-excluded) every */log/ and */coverage/ directory in the tree, including ones a
  # project tracks in git -- a tracked file deleted locally under any nested log/ or coverage/
  # would then never be removed from the remote on the next sync. Only this worktree's own
  # root-level log/ and coverage/ (botsun's Ruby test output) are remote-only build state worth
  # protecting. 'P tmp/' is left unanchored (matches at any depth), unlike those two: a nested
  # web/tmp or rust/tmp on the remote is exactly as much remote-only build state as the root tmp/
  # -- see sync_to's own ':(exclude,glob)**/tmp' and the fallback branch's unanchored
  # '--exclude tmp', both of which already exclude a nested tmp/ from what's sent, same as tmp/
  # itself.
  # 'P /target/', 'P /node_modules/' and 'P /.bundle/' are anchored to the project root, not left
  # to match at any depth like 'P tmp/': an unanchored protect rule here would also shield a stale
  # tmp/rcargo/*/vendor/.bundle/config (BUNDLE_* credentials, shipped before .bundle was name-
  # excluded) from --delete-excluded forever, and likewise any nested target/ or node_modules/ a
  # project happens to have, none of which this host ever builds into directly -- only the
  # root-level dirs cargo/npm/bundler actually write into here need protecting.
  local protect_filters=(
    --filter='P /rust/target/' --filter='P /target/' --filter='P /cc-tmp/' --filter='P tmp/' \
    --filter='P /log/' --filter='P /coverage/' --filter='P /node_modules/' \
    --filter='P /ios/build/' --filter='P /.bundle/' --filter='P /.rbuild-active'
  )
  filelist=$(mktemp) || return 1
  if (cd "$root" && git ls-files -co --exclude-standard -z -- . \
        ':(exclude,glob)**/ios/build' ':(exclude,glob)**/ios/build/**' \
        ':(exclude,glob)**/.bundle' ':(exclude,glob)**/.bundle/**' \
        ':(exclude,glob)**/target' ':(exclude,glob)**/target/**' \
        ':(exclude,glob)**/node_modules' ':(exclude,glob)**/node_modules/**' \
        ':(exclude,glob)**/tmp' ':(exclude,glob)**/tmp/**' \
        ':(exclude,glob)**/.env*' ':(exclude,glob)**/.dev.vars' \
        ':(exclude,glob)**/.wrangler' ':(exclude,glob)**/.wrangler/**' \
        ':(exclude,glob)**/*.pem' ':(exclude,glob)**/*.key' \
        > "$filelist" 2>/dev/null) && [ -s "$filelist" ]; then
    read_rbuild_include "$root" >> "$filelist"
    include_list=$(mktemp) || { rm -f "$filelist"; return 1; }
    rbuild_include_list "$root" "$filelist" "$include_list"
    # --from0 must precede --include-from: rsync reads a *-from file's contents as soon as it
    # parses that option, using whichever line-vs-NUL splitting mode is in effect *at that point*
    # on the command line -- --from0 arriving after --include-from is too late and the whole file
    # is read as a single newline-free "line" instead.
    "$RSYNC" -e "${SSH[*]}" ${remote_rsync[@]+"${remote_rsync[@]}"} -a --delete --delete-excluded "${protect_filters[@]}" \
      --from0 --include-from="$include_list" --exclude='*' \
      "$root/" "$host:tmp/rcargo/$name/"
    rc=$?
    rm -f "$include_list"
  else
    "$RSYNC" -e "${SSH[*]}" ${remote_rsync[@]+"${remote_rsync[@]}"} -a --delete --delete-excluded "${protect_filters[@]}" \
      --exclude target --exclude .git --exclude tmp --exclude node_modules \
      --exclude ios/build --exclude .bundle --exclude '.env*' --exclude .dev.vars --exclude .wrangler \
      --exclude '*.pem' --exclude '*.key' "$root/" "$host:tmp/rcargo/$name/"
    rc=$?
  fi
  rm -f "$filelist"
  [ "$rc" -eq 0 ] || return 1
  # rsync -a preserves the *source's* mtimes: a worktree with no local changes since the last sync
  # leaves this dir's own mtime (and every unchanged file under it) exactly where it was, so a
  # concurrent prune_remote on another slot (keyed off mtime) would otherwise see it as idle even
  # mid-build. Touching a marker with the real, current time on every sync gives prune_remote an
  # honest "last synced" signal independent of whether rsync thought anything changed.
  "${SSH[@]}" "$host" "touch \"tmp/rcargo/$name/.rbuild-active\" 2>/dev/null" || true
}

# prune_remote HOST CURRENT_NAME: best-effort cleanup of stale remote ~/tmp/rcargo/* build dirs
# (each worktree accumulates ~8-15 GB of rust/target/). Never deletes CURRENT_NAME or any dir
# modified (itself, or anything up to 3 levels inside it) within the last 10 minutes (in-flight
# builds on another slot). Deletes dirs older than RBUILD_PRUNE_DAYS (default 3), then the oldest
# inactive dirs beyond the newest RBUILD_MAX_DIRS (default 12; a burst of short-lived lane
# worktrees once left 49 dirs, ~216 GB, all younger than the age cutoff), and if remote free
# space is below RBUILD_MIN_FREE_GB (default 200; 100 sat right at gfew's 90% disk watchdog),
# deletes oldest inactive dirs until free space is at or above that floor.
prune_remote() {
  local host=$1 keep=$2 days=${RBUILD_PRUNE_DAYS:-3} min_gb=${RBUILD_MIN_FREE_GB:-200} max_dirs=${RBUILD_MAX_DIRS:-12}
  name_ok "$keep" || return 0
  case $days in ''|*[!0-9]*) days=3 ;; esac
  case $min_gb in ''|*[!0-9]*) min_gb=200 ;; esac
  case $max_dirs in ''|*[!0-9]*) max_dirs=12 ;; esac
  max_dirs=$((10#$max_dirs))
  # Strip leading zeros (10#... forces base-10): "08"/"09" are all-digit, so the case guards above
  # let them through, but bash/dash arithmetic below (`$(( days * 86400 ))`) treats a leading 0 as
  # an octal prefix and 8/9 aren't valid octal digits -- "value too great for base" aborts pruning.
  days=$((10#$days))
  min_gb=$((10#$min_gb))
  [ "$days" -eq 0 ] && [ "$min_gb" -eq 0 ] && [ "$max_dirs" -eq 0 ] && return 0
  local script body
  # read -r -d '' (not $(cat <<'EOF')) avoids bash 3.2's parser bug on `case ...)` inside $(...).
  IFS= read -r -d '' body <<'EOF' || true
set -u
base="$HOME/tmp/rcargo"
[ -d "$base" ] || exit 0
active_min=10
now=$(date +%s)
mtime_of() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}
free_gb() {
  df -Pk "$base" 2>/dev/null | awk 'NR==2{printf "%d\n", int($4 / 1048576)}'
}
# entry_ok B: mirrors rbuild/remote.sh's own name_ok -- B must be a single, safe path component
# before this script ever builds "$base/$B" and rm -rf's it. '', '.', '..' and a slash would
# otherwise let a crafted/garbled basename escape $base or land on something unintended.
entry_ok() {
  case $1 in
    '' | . | ..) return 1 ;;
    */*) return 1 ;;
    *[!A-Za-z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}
# active DIR: true if DIR itself, or anything up to 3 levels inside it, changed in the last
# active_min minutes. A long-running cold build never touches DIR's own mtime again after the
# sync that created it (cargo/ruby write only inside rust/target/, .bundle/, etc.), so checking
# DIR alone would call an hours-long in-flight build "idle" the moment its sync marker ages past
# active_min; checking 3 levels down catches that ongoing write activity instead.
active() {
  [ -n "$(find "$1" -maxdepth 3 -mmin "-$active_min" -print -quit 2>/dev/null)" ]
}
touch "$base/$keep/.rbuild-active" 2>/dev/null || true
if [ "$days" -gt 0 ]; then
  cutoff=$(( now - days * 86400 ))
  find "$base" -mindepth 1 -maxdepth 1 -type d | while IFS= read -r d; do
    b=$(basename "$d")
    entry_ok "$b" || continue
    [ "$b" = "$keep" ] && continue
    [ -L "$d" ] && continue
    active "$d" && continue
    mt=$(mtime_of "$d")
    [ -n "$mt" ] || continue
    [ "$mt" -lt "$cutoff" ] && rm -rf "$d"
  done
fi
if [ "$max_dirs" -gt 0 ]; then
  # Newest first by last sync (the .rbuild-active marker, else the dir); the current and active
  # dirs count toward the cap but are never deleted.
  find "$base" -mindepth 1 -maxdepth 1 -type d | while IFS= read -r d; do
    b=$(basename "$d")
    entry_ok "$b" || continue
    [ -L "$d" ] && continue
    mt=$(mtime_of "$d/.rbuild-active")
    [ -n "$mt" ] || mt=$(mtime_of "$d")
    [ -n "$mt" ] || continue
    printf '%s %s\n' "$mt" "$b"
  done | sort -rn | tail -n "+$(( max_dirs + 1 ))" | while read -r _mt b; do
    entry_ok "$b" || continue
    [ "$b" = "$keep" ] && continue
    d="$base/$b"
    [ -L "$d" ] && continue
    active "$d" && continue
    rm -rf "$d"
  done
fi
if [ "$min_gb" -gt 0 ]; then
  avail=$(free_gb)
  if [ -n "$avail" ] && [ "$avail" -lt "$min_gb" ]; then
    entries=$(
      find "$base" -mindepth 1 -maxdepth 1 -type d | while IFS= read -r d; do
        b=$(basename "$d")
        entry_ok "$b" || continue
        [ "$b" = "$keep" ] && continue
        [ -L "$d" ] && continue
        active "$d" && continue
        mt=$(mtime_of "$d")
        [ -n "$mt" ] || continue
        printf '%s %s\n' "$mt" "$b"
      done | sort -n
    )
    printf '%s\n' "$entries" | while read -r _mt b; do
      [ -n "$b" ] || continue
      entry_ok "$b" || continue
      avail=$(free_gb)
      [ -n "$avail" ] && [ "$avail" -ge "$min_gb" ] && break
      d="$base/$b"
      [ -L "$d" ] && continue
      rm -rf "$d"
    done
  fi
fi
EOF
  script="keep='$keep'
days=$days
min_gb=$min_gb
max_dirs=$max_dirs
$body"
  # /bin/sh -c, not "\$SHELL -lc": pruning only needs stat/find/df/rm, all on any default PATH, and
  # a fixed POSIX interpreter sidesteps the remote login shell's own globbing quirks entirely (a
  # zsh login shell raises NOMATCH on an unexpanded glob instead of leaving it literal; this script
  # uses `find`, not a bare `for d in "$base"/*`, specifically so that never comes up either way).
  # Best-effort: never fail a build if pruning hits a transient error.
  "${SSH[@]}" "$host" "/bin/sh -c $(printf '%q' "$script")" >/dev/null 2>&1 || true
}

# The env a remote command starts with: lane cargo settings, the host's native-build fixes, Ruby's bundle.
remote_env() {
  local host=$1 name=$2 pass="" v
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
    # cc-tmp is rm -rf'd before the mkdir, not just mkdir -p'd: it was never cleaned between runs,
    # so TryCompile/bindgen scratch files from every past build on this worktree dir accumulated
    # there, working against the exact "No space left on device" problem TMPDIR was routed here to
    # avoid in the first place.
    # LIBCLANG_PATH still points into tmp/spikes/voice-s3's venv (not this repo's to fix: a stable
    # home for it would need an actual relocation on coop, a live-host change out of scope here).
    coop) echo "$common rm -rf \$HOME/tmp/rcargo/\"$name\"/cc-tmp; mkdir -p \$HOME/tmp/rcargo/\"$name\"/cc-tmp; export TMPDIR=\$HOME/tmp/rcargo/\"$name\"/cc-tmp PATH=\$HOME/.local/opt/cmake/bin:\$PATH CMAKE=\$HOME/bin/cmake-serial CMAKE_BUILD_PARALLEL_LEVEL=1 LIBCLANG_PATH=\$HOME/tmp/spikes/voice-s3/clang-venv/lib/python3.14/site-packages/clang/native BINDGEN_EXTRA_CLANG_ARGS=-I/usr/lib/gcc/x86_64-linux-gnu/14/include BUNDLE_PATH=\$HOME/Code/github.com/ericboehs/botsun/.bundle/bundle;" ;;
  esac
}
