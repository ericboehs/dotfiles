#!/bin/bash
# Network-free wrapper and stats checks; run with either /bin/bash or Homebrew bash.
set -eu
bin=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CACHE_HOME="$tmp/cache" PATH="$tmp:$PATH" PI_SUBAGENT_TITLE=fixture
unset RBUILD_REMOTE_ONLY CONTRACT_FRONT CONTRACT_STRICT
mkdir -p "$tmp/repo/rust" "$HOME"
cd "$tmp/repo"
git init -q
printf '#!/bin/bash\nexec "$@"\n' > "$tmp/heavy"
printf '#!/bin/bash\necho cargo-output\nexit 42\n' > "$tmp/cargo"
printf '#!/bin/bash\nexit 1\n' > "$tmp/ssh"
cp "$tmp/ssh" "$tmp/rsync"
chmod +x "$tmp/"{heavy,cargo,ssh,rsync}
export RCARGO_HOST=local
arg=$'a"b\\c\n\t\001'
rc=0
output=$("$BASH" "$bin/rcargo" test "$arg") || rc=$?
[ "$rc" = 42 ] && [ "$output" = cargo-output ] || exit 1
rc=0
RBUILD_REMOTE_ONLY=1 RBUILD_WAIT=0 "$BASH" "$bin/rcargo" check || rc=$?
[ "$rc" = 75 ]
printf '#!/bin/bash\nexit 0\n' > "$tmp/ssh"
rc=0
RBUILD_REMOTE_ONLY=1 RTEST_HOST=gfew "$BASH" "$bin/rtest" bin/test test/foo.rb || rc=$?
[ "$rc" = 75 ]
ruby -rjson -rtime - "$arg" <<'RB'
path = File.expand_path("~/.local/state/rbuild.jsonl")
rows = File.readlines(path).map { |l| JSON.parse(l) }
raise unless rows.size == 3
local, busy, sync = rows
raise unless Time.iso8601(local.fetch("t")).utc?
raise unless local.values_at("tool", "worktree", "args", "host", "slot", "rc", "lane") ==
  ["rcargo", "repo", "test #{ARGV.first}", "local", nil, 42, "fixture"]
raise unless local.fetch("pid").positive? && local.fetch("sync_s").zero?
raise unless %w[wait_s sync_s run_s total_s].all? { |key| local.fetch(key) >= 0 }
raise unless busy.values_at("host", "slot", "rc", "run_s") == ["none", nil, 75, 0]
raise unless sync.values_at("tool", "args", "host", "slot", "rc", "rerun_local_s", "reruns") ==
  ["rtest", "test/foo.rb", "gfew", 1, 75, 0, 0]
File.open(path, "a") { |f| f.puts JSON.generate(local.merge("wait_s" => 5 - local["wait_s"])) }
RB
"$bin/rbuild-stats" 1 | grep -Eq '^rcargo +local +2 +5/2.5 '
printf '#!/bin/bash\ntouch "%s/ready"\nsleep 1\n' "$HOME" > "$tmp/cargo"
"$BASH" "$bin/rcargo" login placeholder >/dev/null &
wrapper=$!
for ((i=0; i<100; i++)); do
  [ ! -f "$HOME/ready" ] || break
  sleep 0.05
done
[ -f "$HOME/ready" ]
kill -TERM "$wrapper"
rc=0
wait "$wrapper" || rc=$?
[ "$rc" = 143 ]
ruby -rjson -e 'rows = File.readlines(ARGV.first); raise unless rows.size == 5 && JSON.parse(rows.last).values_at("rc", "args") == [143, "[redacted]"]' "$HOME/.local/state/rbuild.jsonl"
printf '#!/bin/bash\nexit 42\n' > "$tmp/cargo"
mv "$HOME/.local/state" "$tmp/logs"
touch "$HOME/.local/state"
rc=0
"$BASH" "$bin/rcargo" check >/dev/null || rc=$?
[ "$rc" = 42 ]
echo 'rbuild call log: PASS'
