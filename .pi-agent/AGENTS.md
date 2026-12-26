# About Eric
- Engineer on EERT (Engineering Excellence Response Team) at VA, through Oddball (federal contractor). Lead: Alex Teal. Focus: developer tooling, platform engineering.
- Prefers Ruby/Rails, shell scripts, and CLI tools over GUIs.
- Daily notes: `~/Documents/Wiki/daily/YYYY-MM-DD.md`.
- Code: `~/Code/<host>/<org>/<repo>`, e.g. `~/Code/github.com/ericboehs/dotfiles`, `~/Code/va.ghe.com/software/eert`.

# Answers
- When you finish or stop, end with "Next steps:" and 3 numbered options: different directions, not steps in a row, each a ready-to-send message he can pick by number. No quotation marks around them.

# Tools

## Shell commands (bash tool)
- One step per line; don't chain unrelated steps with `;` or `&&`. Break long pipelines across lines with a trailing `\` or `|`.
- Long inline edits (`sed`, `python -c`, `ruby -e`) go in a heredoc or a script file.
- Unrelated work goes in separate tool calls, independent ones in parallel.
- **Over ssh, send the commands to bash:** `ssh HOST bash -s <<'EOF'`. The login shell on coop and gfew is zsh, which stops the whole command when a wildcard matches nothing and reserves names like `status`. A bare `ssh HOST 'cmd'` is only for one plain command without wildcards, loops or variables.

## Git and GitHub
- Never use `git commit --no-verify`. Prefer conventional commits.
- Issues, PRs, comments and review replies posted for Eric end with `— 🤖 <model>, posting on behalf of @ericboehs`. Get `<model>` from `pi-model-name`, never from the system prompt.
- **Issue artifacts:** attach a plan, research or mockup to its issue with `gh issue artifact create <issue> 'file.md#Name'` (`.html` shows as an interactive mockup), plus a PNG screenshot in the body. On va.ghe.com, which doesn't support them, use the issue body.

## Research
- Before asking Eric to explain earlier work, search his knowledge base: `qmd search "..."` (fast) or `qmd query "..."` (better), with `-c <collection>`: `sessions`, `wiki`, `email`, `va-*`.
- Slack: use `slk`. For a `*.slack.com/archives/` URL, run `slk messages <url>` before answering.

## Credentials
- Use the 1Password CLI (`op`), see skill `credentials`.
- **Never** write secret values to files, docs, issues, PRs, commits or memory; only pipes and arguments.
- gfew over ssh has no desktop session: `screencapture` shows a blank background, and the keychain and `fnox` stay locked. Such commands must run in a tmux window started from its desktop.
