<p align="center">
  <img src="icon.png" width="128" height="128" alt="URL Router icon">
</p>

<h1 align="center">URL Router (<code>URL Router.app</code>)</h1>

A tiny, zero-dependency native macOS default-browser router (~200 lines of Swift + a small Ruby SSH helper) that automatically routes matching links from your primary Mac to a remote Mac over SSH — and brings **Screen Sharing** to the front — while opening everything else locally in Safari (or directly in Microsoft Teams).

Built for a two-Mac workflow (e.g., personal/dev Mac + remote work Mac accessed via macOS Screen Sharing) where you want SharePoint, internal portals, Outlook, and Teams chat links clicked in Slack/terminal/notes to open seamlessly on the remote Mac without copy-pasting URLs.

## Features

- **Zero background RAM:** background-only (`LSUIElement`) app that launches on click, routes the URL, and exits cleanly.
- **Fast (~18 ms warm):** uses an OpenSSH `ControlMaster` socket (`ControlPersist=10m`) and detaches remote `/usr/bin/open` so clicks feel instantaneous.
- **Instant focus switch:** brings macOS **Screen Sharing** to the front when a URL is sent to the remote Mac.
- **Safe URL handling:** passes URLs over SSH `stdin` (never interpolated into a remote shell command), so complex SharePoint/Teams query strings (`&`, `%`, `{`, `}`, `(`, `)`) work untouched.
- **Path-aware routing & Teams split:** keep Teams meeting join links (`/meet`, `/l/meetup-join`, `/dl/launcher`) launching local **Microsoft Teams.app** via `msteams://` (for local mic/camera), while sending Teams chat/channel/message links to **Microsoft Teams.app on the remote Mac** via `msteams://`.
- **Offline fallback:** if the remote Mac is unreachable or a stale SSH `ControlMaster` socket hangs (e.g. after sleep/network changes), a hard time limit kills the attempt, retries once bypassing the socket, then — on any failure — copies the URL to your clipboard and shows a macOS notification so the click isn't lost.
- **Generated native icon:** `make-icon.swift` renders a multi-resolution macOS squircle `AppIcon.icns` during build.

## Files

| File | Purpose |
|---|---|
| `tools/url-router/main.swift` | Native AppKit URL handler (`http`/`https`) and rule matcher |
| `tools/url-router/Info.plist` | Bundle metadata declaring `http`/`https` + `public.html` (required by macOS for Default Web Browser) |
| `tools/url-router/make-icon.swift` | CoreGraphics generator for `AppIcon.icns` |
| `bin/build-url-router` | Compiles, generates icon, ad-hoc signs, and registers `~/Applications/URL Router.app` |
| `bin/open-on-remote` | SSH helper that opens a URL on the remote Mac and focuses Screen Sharing |
| `.config/url-router/rules.txt` | Plain-text host setting and routing rules (`~/.config/url-router/rules.txt`) |
| `test/url-router_test.rb` | Minitest suite testing the compiled binary and URL rewrites |

## Prerequisites

- macOS 14+ with Xcode Command Line Tools (`swiftc`, `codesign`, `iconutil`)
- Passwordless SSH (`BatchMode=yes`) to your remote Mac configured in `~/.ssh/config`
- Remote Login enabled on the remote Mac (`System Settings → General → Sharing → Remote Login`)

## Setup

1. **Build and register the app:**
   ```sh
   ./bin/build-url-router
   ```
   This builds `~/Applications/URL Router.app` and registers it with LaunchServices.

2. **Create or edit `~/.config/url-router/rules.txt`** (first match wins):
   ```txt
   # SSH host alias from ~/.ssh/config
   remote-host work-mac

   # Optional: pin a specific browser on the remote Mac (default: remote Mac's default browser)
   # remote-browser Microsoft Edge

   # Keep public sites local
   !www.example.com

   # Teams meetings launch local Microsoft Teams.app; chats launch Teams on the remote Mac
   teams.microsoft.com/meet -> msteams
   teams.microsoft.com/l/meetup-join -> msteams
   teams.microsoft.com -> remote-msteams

   # Route corporate SharePoint and internal portals to the remote Mac
   corp.sharepoint.com
   *.internal.example.com
   outlook.office365.com
   ```

   **Rule syntax:**
   - `remote-host <ssh-alias>` — SSH host alias for the remote Mac
   - `remote-browser <app>` — optional browser app name on the remote Mac
   - `host.example.com` — exact host match (routes to `remote` by default)
   - `*.example.com` — subdomain wildcard (`sub.example.com` and `a.b.example.com`, not bare `example.com`)
   - `host.example.com/prefix` — optional path prefix (`/prefix` and `/prefix/...`; also inspects Teams `/dl/launcher?url=...` wrappers)
   - `!host.example.com` — shorthand for `host.example.com -> local`
   - Explicit targets via `->`: `remote` (remote default browser), `remote-msteams` (`msteams://` on remote Mac), `local` (local Safari), `msteams` (`msteams://` in local Microsoft Teams.app)

3. **Set as your default browser:**
   Open **System Settings → Desktop & Dock → Default web browser** and choose **URL Router**.
   *(If System Settings was already open, quit and reopen it to refresh the dropdown.)*

## Testing & Environment Variables

Test rule matching or rewrites without opening any browser:
```sh
~/Applications/URL\ Router.app/Contents/MacOS/url-router --match "https://corp.sharepoint.com/sites/Team"
~/Applications/URL\ Router.app/Contents/MacOS/url-router --rewrite-msteams "https://teams.microsoft.com/meet/123456"
ruby test/url-router_test.rb
```
`test/url-router_test.rb` compiles `main.swift` from source into a temp dir for
each run (skipped only if `swiftc` is missing), so it always tests the current
source rather than whatever happens to be installed.

Test end-to-end before switching your default browser:
```sh
open -a "$HOME/Applications/URL Router.app" "https://corp.sharepoint.com/sites/Team"
open-on-remote --host work-mac "https://corp.sharepoint.com/sites/Team"
```

Optional environment variables:
- `URL_ROUTER_CONFIG` — override rules file path (default: `~/.config/url-router/rules.txt`)
- `URL_ROUTER_REMOTE_CMD` — override remote opener executable (default: `~/bin/open-on-remote`)
- `URL_ROUTER_REMOTE_HOST` — fallback SSH host alias when `remote-host` is omitted
- `URL_ROUTER_REMOTE_BROWSER` — fallback remote browser app name when `remote-browser` is omitted
- `URL_ROUTER_REMOTE_TIMEOUT` — SSH `ConnectTimeout` in seconds (default: `5`)
- `URL_ROUTER_LOCAL_BROWSER` — override local browser path (default: Safari via `com.apple.Safari`)

`bin/open-on-remote` also has test-only overrides (point at stubs to assert
argv/stdin without touching the real ssh, clipboard, notifications, or focus):
`URL_ROUTER_SSH_BIN`, `URL_ROUTER_PBCOPY_BIN`, `URL_ROUTER_OSASCRIPT_BIN`,
`URL_ROUTER_OPEN_BIN`, `URL_ROUTER_SOCK_DIR`.
