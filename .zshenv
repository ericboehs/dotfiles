# .zshenv - runs for every zsh invocation, interactive or not.
#
# PATH lives here rather than in .zshrc because .zshrc is only read by
# interactive shells. Anything started with `zsh -c` — the tmux `bind C` pi
# launcher, a script, a command pi's own bash tool spawns — saw nothing but the
# system PATH, so ~/bin, ~/.local/bin and the mise shims were all missing.
#
# Sourced rather than inlined so there is still one list of directories.
# path.zsh declares `typeset -Ug path`, which is what keeps the prepend below
# idempotent across nested shells: duplicates are dropped, leftmost wins.
source "$HOME/.zsh/path.zsh"

# Shims go in front of everything path.zsh added, not behind it.
# ~/bin ships a `slk`, so the order here decides which binary those names
# resolve to. This is the order an interactive shell has always ended up
# with — tools.zsh used to do this prepend after .zshrc had sourced path.zsh
# — and moving it must not quietly change what those names resolve to.
path=("$HOME/.local/share/mise/shims" "$path[@]")

# Temporary: run pi from the local checkout that adds /cd (wrapper in
# ~/.pi/agent/bin/pi -> ~/Code/github.com/ericboehs/pi). Ahead of the mise shims
# on purpose, so it shadows the installed pi. Remove once /cd lands upstream.
path=("$HOME/.pi/agent/bin" "$path[@]")

# GPG_TTY points gpg-agent's pinentry at this shell's terminal. Without it, any
# passphrase prompt over ssh — key generation included — dies with
# "agent_genkey failed: Timeout" (seen on coop). Guarded on stdin being a TTY
# so non-interactive `ssh box cmd` runs don't export a bogus value.
if [[ -t 0 ]]; then
  export GPG_TTY="$(tty)"
fi

# Ask providers for their long prompt cache. On Claude that is the 1-hour TTL
# instead of the 5-minute default; Copilot keeps it (a request after 7.5 idle
# minutes read the whole prefix from cache, against 0 of 631 hits past 5
# minutes without it). OpenAI-style APIs get prompt_cache_retention "24h". A
# provider that rejects the field gets compat.supportsLongCacheRetention: false
# in .pi-agent/models.*.json.
export PI_CACHE_RETENTION=long

# The pi canvas page follows the Omarchy/system theme until one is picked on the
# page (pi-boehsline canvas; a running daemon restarts when this changes).
export PI_CANVAS_THEME=system

# pi-boehsline memory search uses the warm qmd HTTP server (launchd/com.qmd.mcp.plist)
# only when this names it; unset, it shells out to the qmd CLI. A host without the
# server just falls back to the CLI after a refused connection.
export QMD_MCP_URL=http://localhost:8181/mcp

# Botsun's bin/check appends each Rust test that passed only on nextest's retry here, for the
# nightly loop to fix (only on a Mac that runs it).
[ -d ~/tmp/nightly ] && export BOTSUN_FLAKE_LOG=~/tmp/nightly/flakes.md

# Machine-local env, the .zshenv counterpart to .zshrc's .zshrc.local. It has to
# be here rather than there because the things that need it are not interactive:
# a work box's AWS profile and gov-cloud regions, a Homebrew prefix that only
# path_helper adds and only for login shells, a rustup install. `ssh box cmd`
# reads this file and nothing else, so anything left to .zshrc is missing from
# exactly the ssh-driven runs — agent-notify --recv, cron, remote harvests —
# that most need it.
#
# Sourced last so a machine can override the block above, which means a bare
# prepend here lands in front of the mise shims: append (`path+=(...)`) unless
# shadowing a mise-managed tool is the actual intent.
#
# Spelled as `if` rather than `[[ … ]] && source …` for the reason .zshrc gives
# at its own local hook: the && form would leave $? = 1 when the file is absent.
if [[ -f "$HOME/.zshenv.local" ]]; then
  source "$HOME/.zshenv.local"
fi
