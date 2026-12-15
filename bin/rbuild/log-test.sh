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
# Pin sync_to's rsync choice to this stub explicitly: without it, sync_to's own rsync_bin would
# prefer a real Homebrew rsync over this dummy (it's just as executable as the real thing), and a
# real rsync -e-ing the plain "exit 0" ssh stub below talks real rsync protocol over a transport
# that never answers -- "connection unexpectedly closed" -- instead of this test's own intended,
# simple sync failure.
export RBUILD_RSYNC="$tmp/rsync"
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
# Redaction: every credential form hides the whole command; plain commands stay visible.
# All values are obviously fake placeholders.
logged_args() {
  printf '%s\0' "$@" |
    ruby "$bin/rbuild/log.rb" 2026-01-01T00:00:00Z rcargo repo local '' 0 0 0 0 0 1 '' '' '' |
    ruby -rjson -e 'print JSON.parse(STDIN.read).fetch("args")'
}
[ "$(logged_args check --workspace)" = "check --workspace" ]
for form in --auth --pass --passwd --credentials --creds Bearer --private-key --private_key \
  ghp_FAKE0000 github_pat_FAKE0000 xoxb-FAKE-0000 xoxa-FAKE-0000 xoxp-FAKE-0000 xoxr-FAKE-0000 \
  sk-FAKE0000 glpat-FAKE0000 AKIAFAKE0000 xoxe-FAKE-0000 xapp-FAKE-0000 sk_live_FAKE0000 rk_test_FAKE0000 \
  ASIAFAKE0000 eyJFAKE0000 AIzaFAKE0000 xoxc-FAKE xoxd-FAKE --x=ghp_FAKE -Hghp_FAKE; do
  [ "$(logged_args publish "$form" FAKE0000)" = "[redacted]" ] || { echo "not redacted: $form" >&2; exit 1; }
done
# Over-redaction regression: a case-insensitive token-prefix group previously caught ordinary,
# harmless args too -- "--tz=Asia/Tokyo" (via ASIA) and "--ask-me" (via the glued-short-flag case,
# -\p{L} + "sk-" matching the "-a" + "sk-" inside "-ask-"). Neither is credential-shaped.
for safe in --tz=Asia/Tokyo --ask-me; do
  [ "$(logged_args check "$safe")" = "check $safe" ] || { echo "wrongly redacted: $safe" >&2; exit 1; }
done
# rcargo's own echo-redaction check (stderr, never rbuild.jsonl) mirrors log.rb's glued-short-flag
# group: case-sensitive, with POSIX grep's -[[:upper:]] in place of \p{Lu}. Pull the live pattern
# out of bin/rcargo itself (anchored on a literal from inside it, not a line number) so this can't
# silently drift from whatever rcargo actually runs.
rcargo_token_pattern=$(grep -F 'gh[pousr]_' "$bin/rcargo" | grep -oE "'[^']*'" | head -1)
rcargo_token_pattern=${rcargo_token_pattern#\'}
rcargo_token_pattern=${rcargo_token_pattern%\'}
[ -n "$rcargo_token_pattern" ] || { echo "couldn't find rcargo's glued-token-check pattern" >&2; exit 1; }
echo "-Hghp_FAKE0000" | grep -qE "$rcargo_token_pattern" ||
  { echo "rcargo credential grep: a glued short flag (-Hghp_FAKE0000) was not redacted" >&2; exit 1; }
echo "-Hxoxc-FAKE" | grep -qE "$rcargo_token_pattern" ||
  { echo "rcargo credential grep: a glued short flag (-Hxoxc-FAKE) was not redacted" >&2; exit 1; }
echo "owner::ghp_FAKE" | grep -qE "$rcargo_token_pattern" ||
  { echo "rcargo credential grep: a non-glued token (owner::ghp_FAKE) was not redacted" >&2; exit 1; }
# Case-sensitive (no -i, unlike log.rb's plain-keyword group) means a lowercase glued flag no
# longer over-redacts, matching log.rb's own (?-i:...) exact-case token prefixes.
echo "--ask-me" | grep -qE "$rcargo_token_pattern" &&
  { echo "rcargo credential grep: --ask-me was wrongly redacted (glued-flag group must be case-sensitive)" >&2; exit 1; }
# Credential subcommands never reach a remote host, even pinned or with a free slot.
printf '#!/bin/bash\necho ssh-called >> "%s/ssh-calls"\nexit 0\n' "$tmp" > "$tmp/ssh"
printf '#!/bin/bash\necho cargo-local\nexit 0\n' > "$tmp/cargo"
for sub in login logout publish owner yank; do
  output=$(RCARGO_HOST=gfew "$BASH" "$bin/rcargo" "$sub" placeholder 2>/dev/null) || exit 1
  [ "$output" = cargo-local ] || exit 1
  output=$(RCARGO_HOST=gfew "$BASH" "$bin/rcargo" +stable -Z foo "$sub" 2>/dev/null) || exit 1
  [ "$output" = cargo-local ] || exit 1
  rc=0
  RBUILD_REMOTE_ONLY=1 RBUILD_WAIT=0 "$BASH" "$bin/rcargo" "$sub" placeholder >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || { echo "remote-only $sub: rc=$rc" >&2; exit 1; }
done
[ ! -e "$tmp/ssh-calls" ]
# A test filter that merely spells a credential word is still an ordinary cargo run.
rc=0
RBUILD_REMOTE_ONLY=1 RBUILD_WAIT=0 "$BASH" "$bin/rcargo" test owner >/dev/null 2>&1 || rc=$?
[ "$rc" != 2 ]
# rbuild-stats skips rows missing the numeric fields instead of crashing.
printf '%s\n' "{\"t\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"tool\":\"rcargo\",\"host\":\"local\"}" '[1]' \
  >> "$HOME/.local/state/rbuild.jsonl"
"$bin/rbuild-stats" 1 >/dev/null
printf '#!/bin/bash\nexit 42\n' > "$tmp/cargo"
mv "$HOME/.local/state" "$tmp/logs"
touch "$HOME/.local/state"
rc=0
"$BASH" "$bin/rcargo" check >/dev/null || rc=$?
[ "$rc" = 42 ]
echo 'rbuild call log: PASS'
