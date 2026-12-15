# JSONL schema: t (UTC start), tool, worktree basename, args (joined, max 300 chars),
# host (gfew/coop/local/none), slot (one-based or null), wait_s (host selection),
# sync_s (remote sync), run_s (command including remote retries), total_s (wall time),
# rc (exit status), pid, lane (PI_SUBAGENT_TITLE or empty). Times are whole seconds.
# rtest adds rerun_local_s and reruns (number of failed files retried locally).
require "json"

t, tool, worktree, host, slot, wait, sync, run, total, rc, pid, lane, retry_time, count = ARGV.map(&:scrub)
args = STDIN.read.force_encoding("UTF-8").scrub.split("\0", -1)
args.pop
# Omit the entire command for credential-bearing options, assignments, authenticated URLs and
# bare tokens (GitHub, Slack, OpenAI-style, Stripe, GitLab, AWS key ids, JWTs, Google API keys).
# The second alternation's prefixes are bare tokens, so they only fire right after a flag/word
# boundary (start of string, =, :, whitespace, comma, or a glued short flag like -H before a
# value): otherwise "sk-" alone would redact ordinary words like "disk-cache". That whole
# delimiter+prefix alternation is wrapped in (?-i:...): the surrounding /i is for the plain
# keywords (token, pass, auth, ...), but letting it apply here too over-redacted real, harmless
# args -- "--tz=Asia/Tokyo" ([=:\s,] then case-insensitive "asia" matching the ASIA token-prefix)
# lost its value for no reason. Exact-case prefixes keep eyJ/AKIA/ASIA/AIza meaningful while still
# catching every real-world casing of an actual token (ghp_/xoxb-/sk-/... are themselves always
# lowercase). (?-i:...) has to wrap the glued-flag delimiter too, not just the token list: Ruby's
# /i case-folds \p{Lu} (any-case letter) right along with literal characters, so \p{Lu} alone
# outside the (?-i:...) still matched a lowercase letter -- the "a" in "--ask-me" (itself just the
# start of an ordinary word ending in "sk-", a token prefix) -- as a false-positive glued flag.
# Inside (?-i:...), \p{Lu} means what it says: an uppercase letter, as in the real -Hghp_FAKE case.
SENSITIVE = %r{
  \A\w+= | token | pass | secret | cred | auth | bearer | api[-_]?key | private[-_]?key |
  ://[^/]*@ |
  (?-i:(?:\A|[=:\s,]|-\p{Lu})(?:gh[pousr]_ | github_pat_ | xox[a-z]- | xapp- | sk- | [sr]k_(?:live|test)_ | glpat- | AKIA | ASIA | eyJ | AIza))
}xi
sensitive = args.include?("login") || args.any? { |arg| arg.match?(SENSITIVE) }
args.select! { |arg| arg.end_with?(".rb") } if tool == "rtest"
row = { t: t, tool: tool, worktree: worktree, args: sensitive ? "[redacted]" : args.join(" ")[0, 300],
        host: host, slot: slot.empty? ? nil : slot.to_i, wait_s: wait.to_i, sync_s: sync.to_i,
        run_s: run.to_i, total_s: total.to_i, rc: rc.to_i, pid: pid.to_i, lane: lane }
row.merge!(rerun_local_s: retry_time.to_i, reruns: count.to_i) if tool == "rtest"
puts JSON.generate(row)
