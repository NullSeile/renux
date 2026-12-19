<p align="center"><img src="data/icons/dev.renux.png" width="128" alt="Renux icon: a penguin seen close up"></p>

# Renux

A native Linux client for [Rex](https://rex.superlogical.com), written in Zig with GTK4 and
libadwaita. It shows a Rex server's sessions, windows and panes, with live terminals drawn
through libghostty-vt.

Renux is an independent project, not made by the Rex team. It is early, so expect rough edges,
and please report them as [issues](https://github.com/zenodea/renux/issues).

[![A minute of Renux: find and file peek in a shell, a floating pane, the activity panel, the agent board, the overview, a CRT shader, and the window without its background](docs/screenshots/demo.webp)](docs/screenshots/demo.mp4)

## What it does

- **Your Rex sessions, as they are.** Sessions, tabs, panes and key bindings come from the Rex
  server, so they match the Rex app and your phone.
- **Fast terminals.** Drawn with libghostty-vt, with selection, find, links, and your own font
  and theme.
- **Keyboard copying.** [Copy mode](docs/copy-mode.md) holds the scrollback still while you
  search and select with Vim keys.
- **Every tab at once.** The overview zooms out to a live grid of all your tabs, with a dot for
  each agent's state.
- **Room for your panes.** Resize the sidebar, or turn off the window background so panes float
  as cards over your desktop.
- **Your agents at a glance.** Panes show what their coding agent is doing, and the agent board
  sorts them by state. Renux can [keep the computer awake](docs/keep-awake.md) while they work.
- **Files for remote panes.** Drop or paste files into a remote pane: Rex uploads them and types
  their paths. See [file transfers](docs/file-transfers.md).
- **Peek at files.** Ctrl+click a file path to preview it, local or remote: code, pictures or
  PDFs. See [file previews](docs/file-preview.md).
- **Download from a remote pane.** Copy a remote file or folder to your Downloads folder
  straight from its peek.
- **Remote development links.** Ctrl+click a `localhost` link in a remote pane and Renux forwards
  the port and opens it in your browser. See [port forwarding](docs/port-forwarding.md).
- **Several servers.** Connect to Rex on this computer, over Tailscale, or through SSH. See
  [SSH hosts](docs/ssh-hosts.md).
- **Made to look at.** Themes, a see-through window with your desktop's blur, and ten GLSL
  shaders, from a CRT to a cursor that smears as it moves.

| Agent Board | Overview |
|---|---|
| ![Agents sorted into four columns by state](docs/screenshots/board.png) | ![Six tabs in a grid, each showing its terminals, with a dot for each agent's state](docs/screenshots/overview.png) |

| Shaders | No window background |
|---|---|
| ![Three panes drawn through the CRT shader, curved and scanlined](docs/screenshots/shaders.png) | ![Only the terminals: one large pane and two stacked beside it, the desktop showing between them](docs/screenshots/fullscreen.png) |

## Installing

You need a Rex server to connect to.

### NixOS

Add Renux to the inputs in your system flake:

```nix
inputs.renux.url = "github:zenodea/renux";
inputs.renux.inputs.nixpkgs.follows = "nixpkgs";
```

Add `renux` to the arguments of `outputs`. Append this module to your host's `nixosSystem.modules` list:

```nix
({ pkgs, ... }: {
  environment.systemPackages = [ renux.packages.${pkgs.stdenv.hostPlatform.system}.default ];
})
```

Rebuild your system as usual. The package installs the `renux` command and a desktop entry.

### Other Linux distributions

1. Install Zig 0.17 and the libraries, with their development files:

   | Distribution | Command |
   |---|---|
   | Fedora | `sudo dnf install gtk4-devel libadwaita-devel librsvg2-devel poppler-glib-devel` |
   | Debian, Ubuntu | `sudo apt install libgtk-4-dev libadwaita-1-dev librsvg2-dev libpoppler-glib-dev` |
   | Arch Linux | `sudo pacman -S gtk4 libadwaita librsvg poppler-glib` |

2. Build and install into `~/.local`, which puts the program, its desktop entry and its icon
   where your desktop looks for them:

   ```sh
   git clone --recurse-submodules https://github.com/zenodea/renux
   cd renux
   zig build -Doptimize=ReleaseFast -p ~/.local
   ```

3. Start Renux from your applications menu, or run `renux`. With Rex installed on this
   computer, it connects to the Rex server here, and starts it if it isn't running. Otherwise
   it asks for your Rex server's address.

`renux --toggle` shows or hides the running window, for a desktop shortcut.
Settings are kept in `~/.config/renux`.

## Single-window mode

Run `renux --single` to open a fresh local Rex session with one terminal, without the
sidebar or tab strip. Bind that command to your desktop’s terminal shortcut (for example,
Super+Enter). Each launch creates its own session, separate from `renux --toggle`.
Rex prefixes go straight to the terminal, so Ctrl+A moves to the start of the line in
shells that use that shortcut. Single-key shortcuts still work.

For faster launches on Linux, run `renux --prepare-single` once at desktop login and
bind `renux-single` to your shortcut. This keeps one hidden window ready without
connecting to Rex or starting a shell. Opening a local window uses it and prepares
the next one. If none is ready, `renux-single` starts Renux normally. The launcher also
accepts a full window ID, just like `renux --single`.

To open an existing Rex window, choose **Open in Single Window** from its **⋯** menu
in the sidebar, or run the same command from the palette for the current tab. From the
shell, use `renux --single window:ID` with the full `window_id` from `rex window ls --json`.

The standalone view stays on that window even when another client switches tabs. Its panes
are shared, not copies. Closing the desktop window leaves the Rex session running. Closing
the Rex window itself also closes its standalone view.

## Custom program icons

Open **Settings → Themes → Program Icons → Open Folder** or go to
`~/.config/renux/icons/` (`$XDG_CONFIG_HOME/renux/icons/` if set). Drop in `pi.svg` to
replace Pi's icon, or `mytool.svg` to give a new command an icon. Use an SVG with a
transparent background: Renux uses its shape and picks a contrasting foreground color.

To set the tile colors, add a `colors.txt` file in the same folder, with one name and
six-digit hex color per line:

```text
pi 8B5CF6
mytool 2F9E44
```

Without a color, Renux keeps the built-in tile color or uses a neutral tile for new
commands. Names are case-insensitive. An exact command like `nvim.svg` takes priority
over a shared icon like `neovim.svg`. Changes apply while Renux is running. Remove an
SVG to restore the default.

## Keys

Key bindings come from your Rex config, so the keys you know work here. Renux adds an action
of its own to bind there:

```lua
rex.bind("ctrl+a>shift+o", "client.overview.toggle") -- every tab at once
```

The overview and the agent board are off until you switch them on in Settings, under
Developer. The overview is in the command palette too, and has a button at the foot of the
sidebar.

Press your Rex prefix, then `u` (for example, Ctrl+A then U) to **mark a window as unread**.
You can also use the command palette or choose **Mark as Unread** from a window's **•••**
menu. The dot clears when you return to that window, choose **Mark as Read** or quit Renux.
If the keys are already taken, bind `client.tab.mark_unread` in Settings → Shortcuts or
in your Rex config.

The sidebar's eye button shows only agents. Click an agent to focus its pane. As in the
full sidebar, Ctrl-click picks a window, Shift-click picks a range, and dragging moves a
window. Agents sharing a window are picked and moved together. With **Group spawned
windows** on, closing picked windows also closes the windows folded under them.

Under **Developer → Agent Board → Subagents**, **Flat** (the default) gives each agent a
card. **Grouped** lists local subagents under the agent that opened their windows. Click
the subagent count or press `z` to fold or expand the list. Click a row or press Enter
to jump to its pane. Blocked or failed subagents get their own **Attention** cards even
when folded. Renux can only group windows whose parent it saw or remembers. **Hidden**
keeps known subagents off both the board and the activity panel, as the former **Hide
spawned agents** switch did. The sidebar's **Group spawned windows** switch is independent.

Under **Developer → Views**, turn on **Collapse spawned windows by default** to start
groups folded in the sidebar and on the Agent Board. Enable grouping in either view to
use this option. Each view remembers which groups you expand, even when more windows
open under the same parent or you restart Renux.

Under **Developer → Agent Board**, **Attention reasons** shows whether an agent reported a
question, permission request or sign-in prompt to Rex. **Compact cards** keeps messages on
Attention cards and moves the others to hover. **Hide idle** gives the board's full width
to Running, Attention and Done.

Under **Agent Board · Local Repositories**, project names, branches and Git change
summaries are independent switches. Project names enable **By project**, which keeps linked
Git worktrees together. The summary counts tracked changes since the last commit across the
whole checkout, not just an individual agent's edits. Untracked files are excluded.

On Linux, enable **Developer → Views → Agent board** to reveal **Track GitHub pull
requests** under **Agent Board · Local Repositories**. It’s off by default. With it on,
Renux watches Git and GitHub CLI commands run by recognized local agents, even while
the board is closed. It checks the worktree the command used, including linked worktrees,
and verifies PRs with your signed-in GitHub CLI (`gh`). It doesn’t install hooks, read
terminal output or save command lines.

For `git commit`, explicit pushes of the current branch and ordinary `gh pr create`
commands, Renux looks for one open PR on GitHub.com matching the observed branch
and commit. For `gh pr create` with both `--head` and `--base`, Renux can match
those branches even in a temporary checkout.

Renux also recognizes edits such as `gh pr edit 44 -R owner/repo --body-file -` and
`gh api repos/owner/repo/pulls/44 --method PATCH --input -`. The PR number and
repository must be explicit, and the checkout must be on the PR’s source branch.
Viewing a PR or fetching a branch won’t claim it for the agent.

For explicit branch and edit commands, Renux checks the checkout’s GitHub.com `origin`
and compares the command with open PRs locally. It skips forks, ambiguous matches and
repositories with more than 30 open PRs for these lookups.

If Renux missed a PR, copy its `https://github.com/owner/repo/pull/123` URL, select
the local agent’s card and press `Shift+P`. Renux verifies the PR before replacing a
link. Click the number or press `p` to open it. Links follow the PR through review and
closure. They’re kept in memory and cleared when tracking or the board is disabled.

In the overview, the arrow keys or `h` `j` `k` `l` move between tabs, Enter goes to one and
Escape goes back. `x` closes the tab the ring is on, `c` opens a new tab in its session and
goes to it, and `s` groups the tabs by session, then by host, then not at all.

The command palette also offers **Mute or unmute tab**, **Switch host**, **Remove host…**,
and **Refresh sessions**, plus clipboard and pane-management commands. Muting silences a
tab's notifications, activity sounds and launcher badge for this run, without hiding its
activity. Removing a host asks first and leaves its sessions running. See
[the action audit](docs/action-coverage.md) for coverage and platform differences.

**Close Session…** asks for confirmation before ending every program in the current session.

### Copy mode

**Ctrl+Shift+Space** enters copy mode in the focused pane (**Shift+Command+C** on macOS).
The mode chip shows the cursor's row and column, selection kind, and any search being typed.
The entry shortcut can be changed in Settings > Shortcuts, or bound in your Rex config:

```lua
rex.bind("ctrl+a>[", "pane.copy_mode.enter")
```

- Move with `h j k l` or the arrows; `w b e` move by word, `W B E` by whitespace-separated word.
  `0 ^ $` and Home/End move within the logical line; `H M L` within the visible screen.
- `Ctrl+U/D` move half a screen, `Ctrl+B/F` or Page Up/Down a full screen. `g/G` jump to the
  top/bottom of the scrollback; `{` and `}` move between paragraphs. Type a count first to
  repeat a motion (`12k`), or choose a line (`12G`).
- `v` selects characters, `V` whole lines, `Ctrl+V` a rectangle; the same key ends that kind
  of selection. `o` swaps its ends.
- `/` or `?` opens a forward/backward literal search; Enter searches, `n/N` repeat/reverse it.
  `f F t T` find a character in the logical line; `;` and `,` repeat/reverse that find.
- `y` or Enter copies the selection and leaves. `D` copies to the end of the logical line.
  Escape or `q` leaves without copying and restores the original viewport.

Wide characters are one cursor stop, wrapped rows remain one logical line, and copying uses
exactly the same text formatter as mouse selection. [Copy-mode details and actions](docs/copy-mode.md).

A remote host answers to its own Rex config. For the same keys everywhere, turn on
Settings > Remote Hosts > Use this computer's keys on remote hosts.

To rename a host or give it an icon (a laptop, a server, a cloud machine, a Raspberry Pi and
more), open its row in Settings > Remote Hosts. The name and icon show in the sidebar, the
overview and the agent board.

Ctrl+click remote links to `localhost`, `127.0.0.1`, `[::1]` or `0.0.0.0` with an explicit
port to forward and open them. Bind `client.host.forward_port` in your Rex config, or choose
**Forward Port…** in Commands, to discover ports, enter a target, or close a forward.
Forwards listen only on `127.0.0.1` and close when this Renux window quits or the host is removed.
See [port forwarding](docs/port-forwarding.md) for requirements and limitations.

## Building

You need Zig 0.17, GTK 4, libadwaita, librsvg and poppler-glib, with their development files.
On x86-64 or ARM64 Linux with Nix flakes enabled, run `nix develop` in the checkout to get these dependencies.

```sh
git submodule update --init
zig build -Doptimize=ReleaseFast
zig build test
```

The program is `zig-out/bin/renux`. Add `-Ddev` for the development hooks: screenshots, the
test script and the frame log.

`zig build test-upload` checks file uploads against a disposable local Rex server. It needs
`rex` (API revision 11 or newer) and Python 3; it does not use your running sessions.
`zig build test-clipboard` also exercises the GTK paste handler on a private display, including
images and Ctrl+V; it additionally needs `gtk4-broadwayd` and never changes your clipboard.
`zig build test-preview` uses the same isolated setup to check downloads and preview dialogs.
`zig build test-fetch` downloads a folder and a large file from it and compares every byte.
`zig build test-forward` checks TCP forwarding, URL rewriting, reuse and cleanup against a
private Rex server and HTTP target. It needs `rex`, `curl` and Python 3, but no display.

## License

Apache 2.0; see `LICENSE`. Bundled fonts and icons keep their own licenses, noted beside them.
