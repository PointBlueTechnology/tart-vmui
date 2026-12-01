# tart-vmui

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Drive a Tart macOS VM's UI from the host: read the accessibility tree, press
controls, click, type, and take screenshots. The agent stays on the host; the VM
needs no Claude login or API key.

```
Claude Code (host) ──MCP stdio──▶ host/vmui_mcp.py ──tart exec──▶ tart-guest-agent ──▶ vmui (guest)
                                                                                  └──▶ screencapture
```

## Pieces

| Path | What it is |
|---|---|
| `guest/vmui.swift` | Helper that runs inside the VM: AX tree, find, hit-test, AX actions, synthetic mouse and keyboard. |
| `host/vmui_mcp.py` | MCP server (Python stdlib only). Each tool is one `tart exec` call. Installs the helper into the VM when it is missing. |
| `host/mcp_call.py` | Command-line MCP client for testing tools by hand. |
| `build.sh` | Compiles the helper; `./build.sh <vm>` also installs it. |

## Requirements

- Tart 2.x with the Tart guest agent in the VM (all Cirrus Labs images have it).
- The guest agent's user-session process must have **Accessibility** permission in
  the VM. On the Cirrus Labs images it already does; `vmui screen` reports
  `"axTrusted": true`. Screenshots also need **Screen Recording**.
- Swift toolchain on the host (Command Line Tools) to build the helper.

## Setup

```sh
./build.sh mac27                                   # build and install into the running VM
claude mcp add tart-vmui -e TART_VM=mac27 -- python3 "$PWD/host/vmui_mcp.py"
```

Environment variables: `TART_VM` (default `mac27`), `VMUI_HELPER` (path in the
guest, default `/Users/admin/.local/bin/vmui`), `VMUI_BINARY` (host binary to
push), `TART_BIN`.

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

The helper also works directly: `tart exec mac27 /Users/admin/.local/bin/vmui help`.

## Known limits

- Accessibility coverage depends on the app: native AppKit/SwiftUI is rich,
  Electron/web content partial, games and custom-drawn views little or nothing.
  Fall back to screenshots and coordinate clicks there.
- Some apps report stale frames for scrolled content (Finder's sidebar rows, for
  example); `vm_ax_press` by path still works.
- macOS blocks synthetic typing into secure (password) fields.
- Text is typed as Unicode, so autocorrect and auto-capitalization in the target
  app still apply.
- One `tart exec` per call costs roughly 100–300 ms. Fine for testing; a
  persistent guest-side daemon would be the next step for speed.
- Main display only.

## License

MIT. See [LICENSE](LICENSE).

Built by [PointBlue Technology](https://www.pointbluetech.com).
