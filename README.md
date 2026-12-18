<p align="center">
  <img src="Resources/AppIcon.png" width="160" alt="Panespace icon">
</p>

<h1 align="center">Panespace</h1>

<p align="center">
  An i3-style tiling window manager for macOS.<br>
  Your i3 config, instant workspaces, and nothing to disable: no SIP changes, no Dock injection.
</p>

<p align="center"><b>Public beta.</b> Expect rough edges, and please <a href="https://github.com/panelab/panespace/issues">report what breaks</a>.</p>

<p align="center">
  <a href="https://panespace.pages.dev">Website</a> ·
  <a href="https://github.com/panelab/panespace/releases/latest">Download</a> ·
  <a href="#install">Install</a> ·
  <a href="#keys">Keys</a> ·
  <a href="#configuration">Configuration</a>
</p>

## Features

- **i3 layouts.** Horizontal and vertical splits, tabbed and stacking containers, and i3's `move` rules.
- **Instant workspaces.** Panespace keeps its own workspaces, separate from macOS Spaces. Switching has no animation.
- **i3 config syntax.** `bindsym`, modes, `for_window` / `assign` rules, gaps, scratchpad, `back_and_forth`.
- **Mouse.** Drag the edge between two windows and both resize live. Drag a window by its title bar (or `$mod`+drag) and a box shows where it will land: on another window's middle they swap, near an edge it goes beside it on that side, on an empty display it takes the display. Tabs dragged out of a browser or terminal stay on the display you drop them on. Double-click a title bar to zoom that window to the full screen; double-click again to put it back.
- **Window hints.** `hints` puts a letter on every window you can see, on every display; type it to jump there. `hints swap` swaps the focused window with the one you pick.
- **Window switcher.** **Fn + Tab** (`bindsym fn+tab switcher`) searches by app, title or workspace. Use Tab or Shift + Tab to navigate, Return to switch and Esc to cancel.
- **Trackpad gestures.** Swipe sideways with four fingers and the workspaces follow your fingers like Spaces, snapping to the nearest one when you lift. Swipe up to zoom the focused window, down to put it back. Set `gesture_fingers 3` to use three, and turn off macOS's own swipes with the same finger count in System Settings → Trackpad → More Gestures.
- **Animations.** Windows glide when the layout changes: opening and closing, moving and swapping, resizing, and switching workspaces, which slide like macOS Spaces. Turn them off with `animations no`.
- **Menu bar.** Shows the current workspace. Its menu switches workspaces, floats or fullscreens the focused window, changes the layout, and edits settings.
- **Immersive mode.** Auto-hides the macOS menu bar, so windows fill the whole display. The Dock is left to its own macOS setting.
- **Multi-monitor.** Move focus, windows and whole workspaces between displays; the menu bar follows the focused window. Workspaces return to their display when it's plugged back in.
- **Any keyboard layout.** Bindings mean the key that types the letter, on AZERTY, Dvorak or Colemak too (`key_layout qwerty` for US key positions).
- **CLI.** `panespace msg …` works like `i3-msg`.

## Install

Download `Panespace-<version>.zip` from [Releases](https://github.com/panelab/panespace/releases), unzip it into `~/Applications` and open it. The app isn't notarized, so the first time, right-click it and choose **Open**.

Or build it from source (needs Xcode or the Swift toolchain):

```sh
make install       # Panespace.app + Caps.app in ~/Applications, CLIs in ~/.local/bin
make login-item    # start at login
```

On first launch, allow Panespace in **System Settings → Privacy & Security → Accessibility**.

Panespace updates itself: it checks once a day, and **Check for Updates…** is in its menu (turn automatic checks off under **Settings**). Builds from source check too once `Resources/sparkle-public-key` is in place.

Before you start:
- Quit other window managers (AeroSpace, yabai, Amethyst) and turn off Rectangle's drag-to-snap.
- Use one macOS Space per display. Panespace can't see windows on other Spaces.

## Keys

The default bindings leave alt+drag and alt+scroll available to your apps. `$mod` is ⌥ (alt) by default; change it with `set $mod ctrl+alt | caps | cmd | hyper`, or from the menu bar.

| Keys | Action |
|---|---|
| `$mod+1…0` | Switch to workspace 1…10 |
| `$mod+Shift+1…0` | Move the window to a workspace |
| `fn+tab` | Search and switch windows |
| `$mod+space` | Leader: then **one** key (a panel lists them) |

Choose **Settings → Keyboard Shortcuts…** in the menu bar to change an existing binding. Select the command in its mode, enter a combination such as `ctrl+shift+space`, and save. The editor checks for conflicts and preserves surrounding comments and variables.

Inside the switcher, **⌘Y** toggles a preview of the selected window on macOS 14 or later. Previews require Screen Recording access for the running build. Search works without it. Previews refresh only while enabled and close when the switcher closes.

After `$mod+space`:

| Key | Action |
|---|---|
| `space` | Search all windows |
| `a/s/w/d` · `Shift+a/s/w/d` | Focus · move the window left / down / up / right |
| `j` / `Shift+j` | Window hints: jump to / swap with a window |
| `e` / `g` | Toggle split / tabbed |
| `t` / `f` / `z` | Float or tile / fullscreen / zoom |
| `r` | Resize mode: `hjkl` or arrows, `b` to balance, Esc to leave |
| `Tab` | Last workspace |
| `x` / `` ` `` | Move the workspace / focus to the other display |
| `q` | Close the window |
| `Shift+r` / `Shift+e` | Reload the config / quit |

Want i3-style direct keys instead? Add your own `bindsym $mod+h focus left` and so on; any i3 binding works.

## Configuration

Panespace writes a commented default config to `~/.config/panespace/config` on first run. Edit it from the menu bar (**Settings → Edit Config…**) it reloads when you save.

```
set $mod alt
bindsym $mod+Return exec open -na Ghostty   # add any i3 binding you like

gaps inner 8
smart_gaps on
focus_follows_mouse no
animations yes                     # animation_duration 180 (ms)
gestures yes                       # gesture_fingers 4 (or 3)
workspace_indicator number         # menu bar: number | pill | panes | circle | minimal | segmented | dots | tiles
floating_modifier $mod             # opt in: $mod+drag moves, $mod+right-drag resizes (off by default)

workspace 9 output secondary
assign [app="^Slack$"] → 9
for_window [app="^System Settings$"] floating enable
```

Run `panespace check-config` to find mistakes, and `panespace list-windows` to see the app names and titles your rules can match.

## CLI

```sh
panespace msg workspace 3
panespace msg '[app="Safari"] focus'
panespace msg -t get_tree        # get_workspaces, get_config, get_version, get_stats, …
panespace stats                  # key-to-frame latency, frame rate, scan times, CPU, memory
```

## Caps

`Caps.app` is an optional companion app that makes Caps Lock a programmable key. Hold Caps and press a key to open an app, send a shortcut or run a script, set per app in `~/.config/caps/config`. Keys you don't bind pass through to Panespace.

## How it works

- Panespace uses the Accessibility API only. Windows on hidden workspaces are moved to the corner of the screen, so switching workspaces is a single move per window.
- Windows move on a critically damped spring: they start from rest, land softly and never overshoot into a neighbour. Each frame is written to every window in step with the display refresh, with screen updates held until the whole frame is in, so neighbours never gap or overlap mid-move. A new change interrupts a running animation and carries each window on from where it is, at the same speed.
- The layout tree, config parser and command engine are a plain Swift module (`PanespaceCore`) with unit tests.
- The main thread never waits on another app. Window moves run on background queues, one thread per app, so one frozen app can't stall the rest.
- If an app won't shrink below a minimum size, its neighbours make room instead of overlapping it.

## Limitations

- Windows on other macOS Spaces can't be tiled. Apps' own full screen (videos, games) works normally: the window steps out of the layout while it's full screen and returns to its tile after.
- Floating windows aren't kept above tiled ones.
- Not yet supported: `resize set`, marks, `sticky`, title bars.

## Development

```sh
make test     # unit tests
make app      # build and sign the apps
make icon     # regenerate the app icon from scripts/make-icon.swift
```

The website lives in `site/` (static HTML, CSS and a little JS, no build step) and is served at [panespace.pages.dev](https://panespace.pages.dev) by Cloudflare Pages:

```sh
wrangler pages deploy site --project-name panespace --branch main
```

### Releasing

Releases are built and published by GitHub Actions ([release.yml](.github/workflows/release.yml)) when a version tag is pushed:

1. Bump `CFBundleShortVersionString` **and** `CFBundleVersion` in `Resources/Info.plist` and `Resources/Caps-Info.plist`. Sparkle compares `CFBundleVersion`, so it must go up every release.
2. Merge to `main`, then tag and push: `git tag v0.3.0 && git push origin v0.3.0`.
3. The workflow tests, builds universal apps signed with the *Panespace Release Signing* identity, signs the update feed, checks every signature, and publishes `Panespace-<version>.zip`, `Caps-<version>.zip` and `appcast.xml` to the release.

Installed copies find the update through `releases/latest/download/appcast.xml` (Sparkle, EdDSA-signed).

Repository secrets used by the workflow: `SPARKLE_PRIVATE_KEY` (base64 EdDSA seed, the private half of `Resources/sparkle-public-key`), `SIGNING_CERT_P12` (base64 PKCS#12 of the release signing identity) and `SIGNING_CERT_PASSWORD`. Keep offline backups of both keys: a release signed with a different key can't update existing installs, and a different signing identity makes macOS ask for Accessibility again.

`make dist` does the same locally (with the Sparkle key from your Keychain, see `make sparkle-keys`).
