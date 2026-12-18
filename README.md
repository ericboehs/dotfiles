# dotfiles

Personal dotfiles optimized for macOS and zsh. Features modern shell tools, comprehensive git configuration, and a customized development environment.

## Installation

```sh
curl -fsSL https://mise.run | MISE_VERSION=v2026.10.19 sh
git clone https://github.com/ericboehs/dotfiles ~/Code/github.com/ericboehs/dotfiles
cd ~/Code/github.com/ericboehs/dotfiles && mise trust && mise bootstrap
```

mise is pinned: the version above matches `min_version` in `mise.toml`. To
move to a newer one, run `mise self-update <version>`, check that
`mise bootstrap plan` still shows nothing to change, then bump both.

Personal packages for e14 live in `mise.e14.toml`, which mise only loads when
the `e14` config environment is on. On e14, turn it on once with an untracked
`.miserc.toml` before bootstrapping:

```sh
printf 'env = ["e14"]\n' > .miserc.toml
```

Other machines (gfew keeps its own Brewfile in gfe-config) skip that file.

Install mise from `mise.run`, not Homebrew. mise bootstraps itself, so it is
deliberately absent from `[bootstrap.packages]` — whichever copy you install by
hand is the one that runs. Homebrew's build disables `mise self-update` and
lags upstream, and because it lands in `/opt/homebrew/bin` instead of
`~/.local/bin` it papers over a real bug: mise's rubygems plugin shells out to
`mise reshim` after installing any gem with executables, so mason's gem-backed
packages fail on a `mise.run` machine unless that directory is on `PATH`.

Setup is declared in [mise.toml](mise.toml) rather than scripted, so it
converges — re-running only changes what has drifted. Requires mise 2026.8.4
or newer for the per-package `os` filters; older versions say so and stop.
Useful variations:

```sh
mise bootstrap -n                     # preview every change, touch nothing
mise bootstrap --only dotfiles        # just the $HOME symlinks
mise bootstrap --skip macos-defaults  # leave system preferences alone
mise bootstrap dotfiles status        # what's linked, and what has drifted
```

Dotfile linking is all-or-nothing: if $HOME already has real files where
symlinks belong, mise names them and refuses the whole step. `--force-dotfiles`
overrides that, but it *replaces* those files rather than merging them — on a
machine where Homebrew or rbenv had written their own `.zprofile`, that content
is gone. Move anything you want to keep aside first.

One caveat on convergence: the `tools` step runs before the `bootstrap` task,
and a single failed download there — mise resolves runtime versions from
GitHub's releases API, so a GitHub incident is enough — aborts the run before
the task ever starts. The output still reads like a finished bootstrap. If
neovim and tmux look unwarmed, re-run; it picks up where it left off.

Configure git with your personal information:
```sh
cp ~/.gitconfig.private.example ~/.gitconfig.private
$EDITOR ~/.gitconfig.private
```

## Core Components

### Shell (zsh)

- **Prompt**: [Starship](https://starship.rs/) - Fast, customizable prompt
- **Syntax highlighting**: [fast-syntax-highlighting](https://github.com/zdharma-continuum/fast-syntax-highlighting)
- **Autosuggestions**: [zsh-autosuggestions](https://github.com/zsh-users/zsh-autosuggestions)
- **Smart cd**: [zoxide](https://github.com/ajeetdsouza/zoxide) - Directory jumper that learns your habits
- **Abbreviations**: Custom expansion system (see [.zsh/abbreviations.zsh](.zsh/abbreviations.zsh))
  - Type abbreviation + space/enter to expand
  - Extensive git shortcuts (e.g., `gco` → `git checkout`, `gs` → `git status`)
  - GitHub CLI helpers for PRs and workflow runs
- **Notifications**: Auto-notify for long-running commands

### Editor (Neovim)

- Configuration: [LazyVim](https://www.lazyvim.org/)
- Location: `.config/nvim/`
- Custom plugins for CSV, Markdown, Tailwind, and GitHub integration

### Terminal Multiplexer (tmux)

- Prefix: `Ctrl-B` (default)
- Plugins: tmux-yank, tmux-copycat
- Features:
  - Vi-mode copy/paste
  - Mouse support
  - Activity and bell monitoring
  - Custom status line with zoom indicator
  - Auto-renumber windows

### Version Management and Setup

- **Tool**: [mise](https://mise.jdx.dev/) (replaces asdf)
- Manages Node.js, Ruby, Python, and other language runtimes
- Also drives machine setup — packages, `$HOME` symlinks, macOS defaults and
  git checkouts are all declared in [mise.toml](mise.toml) and applied with
  `mise bootstrap`
- `bin/dotfiles-link-check` verifies the result: every path the `[dotfiles]`
  table manages, plus the links the bootstrap tasks make themselves, is still
  a symlink pointing where it should. Writing *over* a link rather than
  through it (`jq … > tmp && mv tmp ~/.gitconfig`) works until the next
  bootstrap renames the file to `.bak` and relinks, at which point the change
  is gone and its cause is days old. The `pre-dotfiles` hook runs the audit
  before that rename, and it takes a path prefix to scope it:
  `dotfiles-link-check ~/.pi`
- It checks the reverse too, which is the quieter failure: config tracked here
  that no `[dotfiles]` entry links. That works perfectly on the machine where
  it was set up by hand and is simply absent on the next one, and nothing about
  the working machine says so — the first run found three, including a
  Hammerspoon config that had been tracked for two years and linked by hand.
  `.dotfiles-unmanaged` lists what is unlinked on purpose (the README, the test
  suite, per-host settings) with the reason.

### Pi coding agent

- Pi itself and its extension packages are version-pinned through mise.
- Stable configuration and local extensions live in [`.pi-agent/`](.pi-agent/).
  Settings are per host (`settings.<hostname>.json`) because pi rewrites them
  at runtime; `bootstrap:pi` links the right one and seeds new machines from
  `settings.default.json`.
- `bootstrap:pi` installs and verifies the pinned package set without tracking
  credentials, sessions, caches, or downloaded package contents.
- `bin/pi-pin` moves a pinned package to a new commit in every profile at once
  and then reconciles the clone pi actually loads. A pin is two pieces of state
  — the sha in `settings.<host>.json` and the checkout under `~/.pi/agent/git`
  — and pi only reconciles the second on `pi update --extensions`, so a bumped
  pin otherwise keeps running the old code until somebody notices. `pi-pin`
  with no arguments lists both shas side by side, compared by ancestry: a
  BEHIND clone needs `pi update`, but an AHEAD one (a commit or a pull made in
  the managed checkout) needs its pin bumped, because `pi update --extensions`
  resets it and silently drops the work. `bootstrap:pi` runs `pi-pin --check`
  first and refuses to reconcile over an ahead clone (`PI_PIN_DISCARD=1`
  overrides), and a global post-commit/post-merge hook (`pi-pin --hook`) warns
  the moment a clone under `~/.pi/agent/git` moves past its pin. A second
  post-merge hook (`pi-pin --pulled`) covers the other hosts: when a dotfiles
  pull brings in a pin bumped elsewhere, every clone now BEHIND its pin is
  moved with a targeted `pi update git:REPO` (never `--extensions`), and AHEAD
  ones only warn. Running sessions still need `/reload`.
- `bootstrap:pi` converges the agent dir (per-host settings link, extension
  packages, pinned npm sources) and then normalizes the `pi` entrypoint per
  platform. Since pi 0.85 upstream ships its own pre-bundled build
  (`dist/bundle/cli.js`, ~150ms boot here), that stock entrypoint wins on
  every machine: `bin/pi-bundle` detects the upstream bundle and exits
  without building, and `bin/pi-native` (official native release binary,
  SHA-verified into `~/.local/share/pi-native`) stays a manual opt-in for
  experiments. Both fall back to stock when their artifact is missing or
  stale, so an upgrade costs speed rather than a working pi.

### Fuzzy Finder

- **Tool**: [fzf](https://github.com/junegunn/fzf)
- Keybindings:
  - `Ctrl-R`: Command history search (with regex support)
  - `Ctrl-T`: File search
- Enhanced with preview windows and custom options

### Git

- **Pager**: [Delta](https://github.com/dandavison/delta) - Syntax-highlighted diffs
- **Features**:
  - GPG signing enabled
  - Conditional includes for different organizations
  - GitHub CLI credential helpers
  - Verbose commits
  - Rebase by default for pulls

### Utilities

Enhanced replacements for common commands:
- `ls` → `lsd` (modern ls with icons and colors)
- `cd` → `zoxide` (smart directory jumping)

## Bin Scripts

Collection of utility scripts in `bin/` including:

- **GitHub**: gh-sprint (EERT board issues by sprint), gh-watch (see below)
- **Tmux utilities**: notes, tmux-agent-save, tmux-agent-restore, tmux-title-format
- **Story watchers**: hn-watch, macrumors-watch (Slack via slack-noti when a story's comments spike; `--install` loads a LaunchAgent that runs `--watch --notify`)
- **Agent mesh**: grok-bot-peer and pi-link (symlinks into pi-agent-link's `contrib/grok-bot`; grok-bot-peer registers Grok as a peer session on this Mac)
- **Pi**: pi-native (opt-in: official release binary, SHA-verified), pi-bundle (retires itself where upstream bundles; kept for older pi), pi-launch, pi-pin (bump a pinned package everywhere and reconcile its clone; lists and guards clones that drift from their pins; reconciles BEHIND clones after a dotfiles pull), pi-ext-check (typecheck + test extensions), pi-ext-prepush (pre-push hook running that check on the pushed sha)
- **Setup integrity**: dotfiles-link-check (every managed path is still the symlink bootstrap made), dotfiles-host-links (`.dotfiles-hosts`: links for some machines only, like LaunchAgents and the qmd collection config; applied by `mise run bootstrap:launchd`), pi-profile-check (that, plus packages a local extension has replaced)
- **Mail**: mail-sync (mbsync → maildir-to-text → `qmd update -c email`, run every 15 min by the `com.boehs.mbsync` LaunchAgent; Slack on ok/fail transitions only, network blips tolerated for 2 hours; LaunchAgent in `launchd/com.boehs.mbsync.plist`, linked on e14 by `.dotfiles-hosts`), maildir-to-text (Maildir → plain text for the qmd `email` collection), mail-archive (himalaya archive that strips colliding U= tags so mbsync assigns fresh UIDs)
- **URL routing**: [`tools/url-router/`](tools/url-router/) — tiny native macOS default-browser router (`URL Router.app`, built via `bin/build-url-router`) that sends matching links to a remote Mac over SSH (`bin/open-on-remote`, focusing Screen Sharing), splits Teams meetings vs chats via `msteams://`, and opens everything else locally in Safari
- **Throwaway macOS VMs**: `vm` (see below)

Retired scripts live in `archive/bin/`, off `$PATH`; its README says what each
one did and when it last ran.

### gh-watch

`bin/gh-watch` polls one repo for pull request activity (opened, merged,
closed, comments, inline comments, reviews, pushes, CI results; issues with
`--issues on`). Each poll is a conditional REST request (a 304 is free) and one
GraphQL query only when something changed, CI is pending, or five minutes have
passed. Auth comes from `gh auth token --hostname HOST` and is only sent to
that host's API.

```sh
gh-watch --once --text --repo octocat/hello-world   # human-readable, temp state
gh-watch --jsonl                                     # watcher contract; needs WATCHER_STATE_DIR
gh-watch --help                                      # act rules, wake team/authors, base filter
```

`--jsonl` reads `state.json` from `$WATCHER_STATE_DIR`, writes only
`state.json.next` (the host commits it on exit 0), and exits 2 with one stderr
line like `gh-watch: GET /repos/acme/widgets/pulls -> 403 ...` on any failure.
The repo and host come from `WATCHER_REPO`/`WATCHER_HOST`, `--repo`/`--host`, or
the git remote of `WATCHER_CWD`/`.`. Tests: `ruby test/gh-watch_test.rb`.

## Throwaway macOS VMs

`bin/vm` wraps [tart](https://tart.run/) to give you disposable macOS guests on
Apple Silicon — useful for testing this bootstrap against a genuinely clean
machine.

```sh
brew install cirruslabs/cli/tart

vm new              # clone a fresh VM named "clean"
vm up               # boot it in a GUI window (-d to detach)
vm ssh              # shell in as admin, no password
vm reset            # wipe it and re-clone — back to pristine, ~3 seconds
vm bootstrap        # clone these dotfiles into it and run `mise bootstrap`
vm ls / vm ip / vm down / vm rm / vm seed
```

`vm bootstrap` is the point of the whole thing: it installs mise, clones this
repo and converges it, so a cold run proves the bootstrap works on a machine
that has never seen it. `--fresh` resets the VM first, `--ref <branch>` picks
the branch, and anything after `--` is passed through to `mise bootstrap`:

```sh
vm bootstrap --fresh --ref my-branch   # cold run, ~4 minutes
vm bootstrap -- --only dotfiles        # just the symlinks
```

It clones from **origin**, not your working tree, so uncommitted work is
invisible to it — push the branch first. `--force-dotfiles` is the default
here, because the base image ships its own `~/.gitconfig` and `~/.zprofile`
and the all-or-nothing dotfiles step would otherwise abort every run.

Every command takes an optional VM name, so `vm new sandbox && vm up sandbox`
runs a second one alongside. Defaults come from `VM_CPU`, `VM_MEM`, `VM_DISK`,
`VM_NAME`, `VM_DISPLAY`, `VM_SSH_KEY`, `VM_BASE_OCI`, `VM_REPO_URL`, and
`VM_REPO_PATH`.

Two golden images sit behind this and are never booted for day-to-day work.
`sequoia-base` is the pulled upstream image; `sequoia-base-keyed` is a clone of
it with your public key appended to `authorized_keys`, built once by `vm seed`.
`new` and `reset` clone from the keyed image, which is why a reset VM is both
instant and still passwordless — pushing a key per-VM would mean re-injecting it
after every reset. Re-run `vm seed` after changing `VM_SSH_KEY`.

Clones are APFS copy-on-write, so a 28GB VM costs almost no disk until it
diverges. Treat these as disposable rather than something to repair.

Worth knowing, both imposed by Apple's Virtualization.framework: at most **two**
macOS guests may run at once, and guests **cannot sign in to iCloud or the App
Store**. Anything needing an Apple ID has to be tested on real hardware.

## Keybindings

### Zsh
- `Esc`: Enter vi command mode
- `Ctrl-Y`: Copy current command to clipboard
- `Ctrl-R`: Fuzzy search command history
- `Ctrl-Alt-L`: Clear screen (zsh built-in; prompt only — see `Ctrl-Shift-L` for
  anything else)

### Tmux
- `Ctrl-h/j/k/l`: Navigate between vim and tmux panes
- `Ctrl-Shift-L`: Clear screen and scrollback
- `Alt-h/l`: Previous/next window
- `Alt-j/k`: Previous/next session
- `Prefix+C`: Open `pi` in a new window
- `Prefix+r`: Resume the pi/claude session that just quit in this pane

## Directory Structure

```
.
├── .config/nvim/        # Neovim configuration
├── .zsh/                # Zsh configuration modules
│   ├── abbreviations.zsh
│   ├── keybindings.zsh
│   ├── history.zsh
│   └── fzf.zsh
├── bin/                 # Utility scripts
├── .gitconfig           # Git configuration
├── .tmux.conf           # Tmux configuration
├── .zshrc               # Zsh initialization
└── mise.toml            # Declarative machine setup (`mise bootstrap`)
```

## License

MIT
