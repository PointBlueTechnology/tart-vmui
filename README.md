# tart-vmui

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Drive a [Tart](https://tart.run) macOS VM's UI from the host: read the
accessibility tree, press controls, click, type, and take screenshots.

tart-vmui is a standard [Model Context Protocol](https://modelcontextprotocol.io)
(MCP) server, so it works with **any MCP client**: Claude Code, Claude Desktop,
Codex, Cursor, VS Code, your own agent, or the bundled command-line client. The
agent stays on the host; the VM needs no AI-client login or API key.

```
MCP client (host) ──MCP stdio──▶ host/vmui_mcp.py ──tart exec──▶ tart-guest-agent ──▶ vmui (guest)
                                                                                 └──▶ screencapture
```

## Pieces

| Path | What it is |
|---|---|
| `guest/vmui.swift` | Helper that runs inside the VM: AX tree, find, hit-test, AX actions, synthetic mouse and keyboard. |
| `host/vmui_mcp.py` | MCP server (Python stdlib only). Each tool is one `tart exec` call. Copies the helper into the VM when it is missing or differs from the host build. |
| `host/mcp_call.py` | Command-line MCP client for testing tools by hand. |
| `build.sh` | Compiles the helper; `./build.sh <vm>` also installs it. |

## Requirements

- [Tart](https://github.com/openai/tart) 2.x on an Apple Silicon Mac running
  macOS 14 (Sonoma) or newer, which `tart exec` requires
  ([install instructions](https://tart.run/quick-start/)).
- A macOS 14 or newer VM: the helper is built for macOS 14+.
- The [Tart guest agent](https://github.com/openai/tart-guest-agent) running in
  the VM. The Cirrus Labs macOS images (`ghcr.io/cirruslabs/macos-*`, built from
  [cirruslabs/macos-image-templates](https://github.com/cirruslabs/macos-image-templates))
  include it.
- The guest agent's user-session process must have **Accessibility** permission in
  the VM. On the Cirrus Labs images it already does; `vmui screen` reports
  `"axTrusted": true`. Screenshots also need **Screen Recording**.
- Swift toolchain on the host (Command Line Tools) to build the helper.

## Setup

In the commands below, `<vm-name>` is the name of **the Tart VM you want to
control**, exactly as it appears in the `Name` column of `tart list` (for
example `sequoia-test`). The VM must be running.

```sh
tart list                                   # find your VM's name
./build.sh <vm-name>                        # build the helper and install it into that VM
```

### Register the server with your MCP client

The server speaks MCP over stdio (it exposes tools only) and needs nothing
beyond Python 3. Any client that can launch a stdio server can use it: give it
the command `python3 /absolute/path/to/tart-vmui/host/vmui_mcp.py` and, if you
want, the environment variable `TART_VM`.

Most clients accept a JSON entry of this shape; the surrounding key (here
`mcpServers`) and the file it goes in depend on the client, so check its docs:

```json
{
  "mcpServers": {
    "tart-vmui": {
      "command": "python3",
      "args": ["/absolute/path/to/tart-vmui/host/vmui_mcp.py"],
      "env": { "TART_VM": "<vm-name>" }
    }
  }
}
```

Examples for two command-line clients:

```sh
# Claude Code
claude mcp add -s user tart-vmui -e TART_VM=<vm-name> -- python3 "$PWD/host/vmui_mcp.py"
```

```toml
# Codex CLI: ~/.codex/config.toml
[mcp_servers.tart-vmui]
command = "python3"
args = ["/absolute/path/to/tart-vmui/host/vmui_mcp.py"]
env = { TART_VM = "<vm-name>" }
```

To try the tools without any AI client, use `host/mcp_call.py` (see
[Manual testing](#manual-testing)).

### Choosing the VM

`TART_VM` tells the MCP server which VM its tools act on. You can leave it out:
the server then controls whichever local VM is running, and returns an error
asking you to set `TART_VM` if none or more than one is running. Set it when you
run several VMs at once, or to make sure tools never act on the wrong one. To
switch VMs, change `TART_VM` in your client's configuration for the server and
restart or reconnect it. `vm_list_apps` reports which VM is in use.

| Variable | Meaning | Default |
|---|---|---|
| `TART_VM` | Name of the Tart VM to control (from `tart list`) | the single running local VM |
| `VMUI_HELPER` | Path of the helper inside the VM | `~/.local/bin/vmui` of the VM user |
| `VMUI_BINARY` | Helper binary on the host, copied into the VM when the VM's copy is missing or different | `build/vmui` |

### Updating

After `git pull`, run `./build.sh`. The next time the server uses a VM, it
notices the VM's helper differs from the new build and replaces it, so you don't
need to reinstall by hand in each VM or clone.
| `TART_BIN` | `tart` executable | `tart` on `PATH` |

## Tools

| Tool | Purpose |
|---|---|
| `vm_screenshot` | JPEG of the main display plus the pixel→point factor. |
| `vm_list_apps` | Running GUI apps and the frontmost one. |
| `vm_ax_tree` | Compact one-line-per-element tree with paths, frames (points) and actions. |
| `vm_ax_find` | Search by role and/or text; returns paths, frames, centers. |
| `vm_ax_hit` | Element under a point. |
| `vm_ax_press` | Perform an AX action by path (AXPress, AXOpen, AXRaise, …). |
| `vm_ax_set_value` | Set AXValue on a text field or area. |
| `vm_focus` | Bring an app to the front, or focus one of its elements. |
| `vm_open_app` | Launch/activate by name or bundle id. |
| `vm_click`, `vm_drag`, `vm_scroll` | Mouse input in screen points (or screenshot pixels with `from_screenshot`). |
| `vm_type`, `vm_key` | Text and key combos (`cmd+shift+n`, `return`, `cmd+a delete`). |

Prefer `vm_ax_find` + `vm_ax_press` over coordinate clicks: it is exact and
survives window moves. Paths are child indexes and go stale when the UI changes,
so re-query after anything that opens, closes or reorders windows.

When the app sets accessibility identifiers (`setAccessibilityIdentifier` in
AppKit, `.accessibilityIdentifier(_:)` in SwiftUI), pass `id` instead of `path`
to `vm_ax_tree`, `vm_ax_find`, `vm_ax_press`, `vm_ax_set_value` and `vm_focus`.
An identifier stays valid across runs and UI changes, so it suits scripted
tests. It must match exactly one element: none or several is an error that
lists the matching paths, never a guess. A stale path whose indexes still exist
silently selects a different element, which an identifier can't.

## Coordinates

AX frames and all input tools use global display **points**, top-left origin.
Screenshots are scaled to at most 1568 px on the long edge; the tool result
states the factor (screen point = image pixel × factor). Pass
`"from_screenshot": true` to click/drag/scroll/hit with image coordinates and the
server converts using the latest screenshot.

## Manual testing

```sh
python3 host/mcp_call.py list
python3 host/mcp_call.py vm_ax_tree '{"app":"Finder","max_nodes":40}'
python3 host/mcp_call.py vm_screenshot '{}' --save /tmp/shot.jpg
python3 host/mcp_call.py vm_screenshot '{}' -- vm_click '{"x":300,"y":200,"from_screenshot":true}'
```

The helper also works directly: `tart exec <vm-name> /Users/admin/.local/bin/vmui help`
(the path is `~/.local/bin/vmui` of the VM user; `admin` on the Cirrus Labs images).

## Known limits

- Accessibility coverage depends on the app: native AppKit/SwiftUI is rich,
  Electron/web content partial, games and custom-drawn views little or nothing.
  Fall back to screenshots and coordinate clicks there.
- Some apps report stale frames for scrolled content (Finder's sidebar rows, for
  example); `vm_ax_press` by path still works.
- macOS blocks synthetic typing into secure (password) fields.
- Key combos accept the modifiers `cmd`, `shift`, `alt` (`opt`), `ctrl` and `fn`;
  anything else is rejected rather than guessed.
- Text is typed as Unicode, so autocorrect and auto-capitalization in the target
  app still apply.
- One `tart exec` per call costs roughly 100–300 ms. Fine for testing; a
  persistent guest-side daemon would be the next step for speed.
- Main display only.

## Security considerations

tart-vmui gives whatever drives it full control of the VM's user interface. Keep
the following in mind, especially when the driver is an AI model.

- **The VM is the trust boundary.** Every tool acts inside the VM as the logged-in
  user, with the Accessibility and Screen Recording rights the guest agent holds.
  Treat the VM as disposable: use snapshots (`tart clone`), and keep personal
  accounts, real credentials and sensitive files out of it.
- **Tool results are untrusted input.** Accessibility text, window titles, field
  values and screenshots all come from apps in the VM. A web page or document
  open there can contain text written to manipulate the model reading it (prompt
  injection). Review what the agent is asked to do, and prefer clients that ask
  for approval before acting.
- **The VM can reach your network.** With Tart's default shared (NAT) networking
  the guest can connect to services on the host and, usually, your local network.
  Consider `tart run --net-softnet` (Softnet) to limit it to the internet.
- **The clipboard is shared by default.** `tart run` shares the clipboard between
  host and guest when the guest agent is installed, so anything in the VM can read
  what you copy on the host. Start the VM with `--no-clipboard` if that matters.
- **Shared folders.** If you pass folders with `tart run --dir`, add `:ro` unless
  the VM needs to write to them.
- **What the server itself does.** It runs only `tart` on the host and passes tool
  arguments to the helper as separate arguments, never through a shell. Secure
  (password) fields in the VM reject the synthetic typing it uses.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Related projects

- **[Tart](https://tart.run)** ([source](https://github.com/openai/tart)): the
  virtualization toolset this project builds on. It creates and runs the macOS
  VMs and provides `tart exec`, which every tool here uses.
- **[Tart guest agent](https://github.com/openai/tart-guest-agent)**: runs
  inside the VM and carries out `tart exec` requests, including in the logged-in
  user's session, which is what gives `vmui` access to the screen and the
  accessibility API.
- **[macOS image templates](https://github.com/cirruslabs/macos-image-templates)**:
  the Cirrus Labs Packer templates behind the `ghcr.io/cirruslabs/macos-*` VM
  images, with and without Xcode.

tart-vmui is an independent project and is not affiliated with or endorsed by
the Tart maintainers. Tart is distributed under its own license; see
[Tart's LICENSE](https://github.com/openai/tart/blob/main/LICENSE) for its terms.

## License

MIT. See [LICENSE](LICENSE).

Built by [PointBlue Technology](https://www.pointbluetech.com).
