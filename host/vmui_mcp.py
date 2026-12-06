#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 PointBlue Technology — https://www.pointbluetech.com
"""vmui MCP server: drive a Tart macOS VM's UI from the host.

Every tool is a `tart exec` call into the guest, running the `vmui` helper
(accessibility tree + synthetic input) or a stock macOS command. Nothing runs
inside the VM except what the guest agent starts on request, so the VM needs no
AI-client login or API key.

Stdlib only. A standard MCP server over stdio (newline-delimited JSON-RPC 2.0)
that works with any MCP client.

Environment:
  TART_VM        Name of the Tart VM to control, exactly as `tart list` shows it.
                 Optional: when unset, the server uses the one running local VM
                 and reports an error if none or several are running.
  TART_BIN       tart executable (default: tart on PATH)
  VMUI_HELPER    helper path inside the guest (default: ~/.local/bin/vmui of the
                 VM user the guest agent runs as)
  VMUI_BINARY    host path of the compiled helper (default: ../build/vmui next to
                 this file). When it exists, the server copies it into the VM if the
                 VM's copy is missing or differs, so a rebuilt helper is picked up.
"""

import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys

VM_ENV = os.environ.get("TART_VM", "").strip()
TART = os.environ.get("TART_BIN") or shutil.which("tart") or "/opt/homebrew/bin/tart"
HELPER_ENV = os.environ.get("VMUI_HELPER", "").strip()
BINARY = os.environ.get(
    "VMUI_BINARY",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "build", "vmui"),
)
SERVER_INFO = {"name": "tart-vmui", "title": "Tart VM UI control", "version": "0.1.4",
               "websiteUrl": "https://github.com/PointBlueTechnology/tart-vmui"}

# MCP protocol revisions this server can speak, newest first. It only uses tools,
# which are unchanged across these revisions.
PROTOCOL_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

# Screenshot pixels -> screen points, from the most recent vm_screenshot.
state = {"shot_factor": None}
_helper_paths = {}   # vm name -> helper path inside that VM
_synced = set()      # (vm name, host binary sha256) already checked this process


class ToolError(Exception):
    pass


# --------------------------------------------------------------------------- tart

def target_vm():
    """The VM to control: TART_VM if set, else the single running local VM."""
    if VM_ENV:
        return VM_ENV
    try:
        vms = json.loads(subprocess.run([TART, "list", "--format", "json"], capture_output=True,
                                        timeout=30).stdout or b"[]")
    except Exception as e:
        raise ToolError(f"TART_VM is not set and `tart list` failed: {e}")
    running = [v["Name"] for v in vms if v.get("Source") == "local" and v.get("Running")]
    if len(running) == 1:
        return running[0]
    if not running:
        raise ToolError("TART_VM is not set and no Tart VM is running. Start one with "
                        "`tart run <name>`, or set TART_VM to the VM to control.")
    raise ToolError(f"TART_VM is not set and several VMs are running ({', '.join(running)}). "
                    "Set TART_VM in the MCP server's environment to the one to control.")


def tart_exec(args, stdin=None, timeout=60):
    VM = target_vm()
    try:
        p = subprocess.run(
            [TART, "exec"] + (["-i"] if stdin is not None else []) + [VM] + args,
            input=stdin, capture_output=True, timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        raise ToolError(f"timed out after {timeout}s: {' '.join(args[:3])}")
    err = p.stderr.decode(errors="replace").strip()
    if p.returncode != 0 and "does not exist" in err.lower():
        how = "from TART_VM" if VM_ENV else "picked automatically"
        raise ToolError(f"No Tart VM named '{VM}' ({how}). Run `tart list` and set TART_VM "
                        "to the name of the VM you want to control.")
    if p.returncode != 0 and ("not running" in err.lower() or "guest agent" in err.lower()):
        raise ToolError(f"VM '{VM}' is not reachable: {err}. Start it with `tart run {VM}`.")
    return p.returncode, p.stdout, err


def helper_path():
    """Where the helper lives in the VM: VMUI_HELPER, or ~/.local/bin/vmui of the guest user."""
    if HELPER_ENV:
        return HELPER_ENV
    vm = target_vm()
    if vm not in _helper_paths:
        code, out, err = tart_exec(["/bin/sh", "-c", 'printf %s "$HOME"'])
        home = out.decode(errors="replace").strip()
        if code != 0 or not home.startswith("/"):
            raise ToolError(f"could not find the VM user's home folder: {err or home}")
        _helper_paths[vm] = home + "/.local/bin/vmui"
    return _helper_paths[vm]


def install_helper(path, data):
    q = shlex.quote(path)
    d = shlex.quote(os.path.dirname(path))
    code, _, err = tart_exec(["/bin/sh", "-c", f"mkdir -p {d} && cat > {q} && chmod +x {q}"], stdin=data)
    if code != 0:
        raise ToolError(f"installing vmui into the VM failed: {err}")


def ensure_helper():
    """Make sure the VM has the helper, matching the host build when there is one."""
    path = helper_path()
    if not os.path.exists(BINARY):
        if tart_exec(["/bin/test", "-x", path])[0] != 0:
            raise ToolError(f"vmui is not installed in the VM at {path}, and there is no host build at "
                            f"{BINARY} to install. Run build.sh.")
        return path
    with open(BINARY, "rb") as f:
        data = f.read()
    key = (target_vm(), hashlib.sha256(data).hexdigest())
    if key not in _synced:
        code, out, _ = tart_exec(["/usr/bin/shasum", "-a", "256", path])
        remote = out.decode(errors="replace").split()[0] if code == 0 and out.strip() else None
        if remote != key[1]:
            install_helper(path, data)
        _synced.add(key)
    return path


def vmui(*args, raw=False):
    """Run the guest helper. Returns parsed JSON, or text when raw=True."""
    argv = [ensure_helper()] + [str(a) for a in args]
    code, out, err = tart_exec(argv)
    text = out.decode(errors="replace").strip()
    if raw:
        if code != 0:
            raise ToolError(_err_text(text, err))
        return text
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        raise ToolError(_err_text(text, err) or f"vmui exited {code} with no output")
    if not data.get("ok", False):
        raise ToolError(data.get("error", "unknown vmui error"))
    data.pop("ok", None)
    return data


def _err_text(out, err):
    try:
        return json.loads(out).get("error") or err
    except Exception:
        return (out + "\n" + err).strip()


def int_arg(a, key, default, lo, hi):
    """An optional integer argument, clamped to [lo, hi]. 0 is a real value, not 'unset'."""
    v = a.get(key)
    if v is None:
        return default
    try:
        v = int(v)
    except (TypeError, ValueError):
        raise ToolError(f"{key} must be an integer")
    return max(lo, min(hi, v))


def str_arg(a, key, required=False):
    v = a.get(key)
    if v is None or v == "":
        if required:
            raise ToolError(f"{key} is required")
        return None
    if not isinstance(v, str):
        raise ToolError(f"{key} must be a string")
    return v


def app_args(a):
    app = str_arg(a, "app")
    return ["--app", app] if app else []


def target_args(a, required=False):
    """The element to act on: its path, or its exact accessibility identifier."""
    path, ident = str_arg(a, "path"), str_arg(a, "id")
    if path and ident:
        raise ToolError("give path or id, not both")
    if path:
        return ["--path", path]
    if ident:
        return ["--id", ident]
    if required:
        raise ToolError("give path, or id (the element's accessibility identifier)")
    return []


def to_points(a, xk="x", yk="y"):
    """Convert coordinates given in screenshot pixels into screen points if asked."""
    try:
        x, y = float(a[xk]), float(a[yk])
    except KeyError as e:
        raise ToolError(f"{e.args[0]} is required")
    except (TypeError, ValueError):
        raise ToolError(f"{xk} and {yk} must be numbers")
    if a.get("from_screenshot"):
        f = state["shot_factor"]
        if f is None:
            raise ToolError("from_screenshot=true but no vm_screenshot has been taken yet")
        x, y = x * f, y * f
    return round(x), round(y)


# --------------------------------------------------------------------------- tools

def t_screenshot(a):
    max_dim = int_arg(a, "max_width", 1568, 200, 4096)
    helper = shlex.quote(ensure_helper())
    script = (
        f"S=$({helper} screen) || exit 3; echo \"$S\"; echo ---; "
        "/usr/sbin/screencapture -x -t jpg /tmp/vmui_full.jpg || exit 4; "
        f"/usr/bin/sips -Z {max_dim} -s format jpeg -s formatOptions 80 /tmp/vmui_full.jpg --out /tmp/vmui.jpg >/dev/null || exit 5; "
        "/usr/bin/sips -g pixelWidth -g pixelHeight /tmp/vmui.jpg | awk '/pixel/{print $2}' | paste -sd' ' -; echo ---; "
        "/usr/bin/base64 -i /tmp/vmui.jpg; rm -f /tmp/vmui_full.jpg /tmp/vmui.jpg"
    )
    code, out, err = tart_exec(["/bin/sh", "-c", script], timeout=90)
    if code != 0:
        raise ToolError(f"screenshot failed (exit {code}): {err}")
    screen_json, dims, b64 = out.decode().split("---\n", 2)
    screen = json.loads(screen_json)
    iw, ih = (int(v) for v in dims.split())
    factor = screen["width"] / iw
    state["shot_factor"] = factor
    note = (
        f"Screenshot {iw}x{ih} px of a {screen['width']}x{screen['height']} pt screen. "
        f"Screen point = image pixel x {factor:.4f}. Pass from_screenshot=true to click/drag/scroll/hit "
        f"with image coordinates, or use AX frames (already in points) directly. "
        f"Mouse at {screen['mouse']['x']},{screen['mouse']['y']} pt."
    )
    return [{"type": "image", "data": "".join(b64.split()), "mimeType": "image/jpeg"},
            {"type": "text", "text": note}]


def t_list_apps(a):
    return {"vm": target_vm(), **vmui("apps")}


def t_ax_tree(a):
    args = ["tree"] + app_args(a) + target_args(a)
    if a.get("depth") is not None:
        args += ["--depth", int_arg(a, "depth", 25, 0, 100)]
    args += ["--max", int_arg(a, "max_nodes", 400, 1, 5000)]
    if a.get("include_menus"):
        args.append("--menus")
    return vmui(*args, raw=True)


def t_ax_find(a):
    args = ["find"] + app_args(a)
    role, text, ident = str_arg(a, "role"), str_arg(a, "text"), str_arg(a, "id")
    if role:
        args += ["--role", role]
    if text:
        args += ["--text", text]
    if ident:
        args += ["--id", ident]
    if not (role or text or ident):
        raise ToolError("give role, text and/or id")
    args += ["--limit", int_arg(a, "limit", 30, 1, 500)]
    return vmui(*args)


def t_ax_hit(a):
    x, y = to_points(a)
    return vmui("hit", "--x", x, "--y", y)


def t_ax_press(a):
    args = ["press"] + app_args(a) + target_args(a, required=True)
    if str_arg(a, "action"):
        args += ["--action", a["action"]]
    return vmui(*args)


def t_ax_set_value(a):
    value = a.get("value")
    if not isinstance(value, str):
        raise ToolError("value must be a string")
    return vmui("setvalue", *app_args(a), *target_args(a, required=True), "--value", value)


def t_focus(a):
    return vmui("focus", *app_args(a), *target_args(a))


def t_open_app(a):
    name = str_arg(a, "name", required=True)
    # Names like "zoom.us" contain dots too, so try both ways: bundle id first when it looks like one.
    looks_like_id = "." in name and " " not in name
    attempts = [["-b", name], ["-a", name]] if looks_like_id else [["-a", name], ["-b", name]]
    errors = []
    for flag_and_name in attempts:
        code, _, err = tart_exec(["/usr/bin/open"] + flag_and_name)
        if code == 0:
            return {"opened": name, "as": "bundle id" if flag_and_name[0] == "-b" else "app name"}
        errors.append(err)
    raise ToolError(f"could not open {name}: " + " / ".join(e for e in errors if e))


def t_click(a):
    x, y = to_points(a)
    args = ["click", "--x", x, "--y", y]
    if a.get("button") == "right":
        args += ["--button", "right"]
    if a.get("count") is not None:
        args += ["--count", int_arg(a, "count", 1, 1, 3)]
    if str_arg(a, "modifiers"):
        args += ["--modifiers", a["modifiers"]]
    return vmui(*args)


def t_drag(a):
    x, y = to_points(a)
    x2, y2 = to_points(a, "x2", "y2")
    return vmui("drag", "--x", x, "--y", y, "--x2", x2, "--y2", y2)


def t_scroll(a):
    args = ["scroll", "--dy", int(a.get("dy") or 0), "--dx", int(a.get("dx") or 0)]
    if a.get("x") is not None and a.get("y") is not None:
        x, y = to_points(a)
        args += ["--x", x, "--y", y]
    return vmui(*args)


def t_type(a):
    return vmui("type", "--text", a["text"])


def t_key(a):
    return vmui("key", "--keys", a["keys"])


APP = {"type": "string", "description": "App name or bundle id. Omit for the frontmost app."}
ID = {"type": "string", "description": "The element's exact accessibility identifier, instead of path. Stable across runs; must match exactly one element."}
XY = {"x": {"type": "number"}, "y": {"type": "number"}}
FROM_SHOT = {"type": "boolean", "description": "Coordinates are pixels in the last vm_screenshot image rather than screen points."}

TOOLS = [
    ("vm_screenshot", t_screenshot,
     "Screenshot the VM's main display. Returns the image plus the pixel-to-point factor. "
     "Prefer vm_ax_tree/vm_ax_find for locating controls; use screenshots to see visual state.",
     {"max_width": {"type": "integer", "description": "Longest edge in px (default 1568)."}}, []),
    ("vm_list_apps", t_list_apps,
     "List running GUI apps in the VM and which one is frontmost. Also reports which Tart VM is being controlled.",
     {}, []),
    ("vm_ax_tree", t_ax_tree,
     "Accessibility tree of an app, one element per line: `path role \"title\" value=… [x,y wxh] (actions)`. "
     "Frames are screen points. Paths are child indexes from the app element and go stale when the UI changes. "
     "Empty unlabeled groups are collapsed. The menu bar is omitted unless include_menus.",
     {"app": APP, "path": {"type": "string", "description": "Start at this element, e.g. \"0.2\"."}, "id": ID,
      "depth": {"type": "integer"}, "max_nodes": {"type": "integer", "description": "Default 400."},
      "include_menus": {"type": "boolean"}}, []),
    ("vm_ax_find", t_ax_find,
     "Find elements by role (e.g. button, AXTextField, AXCloseButton) and/or text in title, "
     "description, value or identifier, and/or by exact identifier (id). Returns paths, frames and centers in points.",
     {"app": APP, "role": {"type": "string"}, "text": {"type": "string"}, "id": ID, "limit": {"type": "integer"}}, []),
    ("vm_ax_hit", t_ax_hit, "Which accessibility element is at a screen point.",
     {**XY, "from_screenshot": FROM_SHOT}, ["x", "y"]),
    ("vm_ax_press", t_ax_press,
     "Perform an accessibility action on an element, by path or id (default AXPress). More reliable than clicking.",
     {"app": APP, "path": {"type": "string"}, "id": ID, "action": {"type": "string", "description": "e.g. AXPress, AXOpen, AXRaise, AXConfirm"}},
     []),
    ("vm_ax_set_value", t_ax_set_value, "Set an element's AXValue directly (text fields, text areas), by path or id.",
     {"app": APP, "path": {"type": "string"}, "id": ID, "value": {"type": "string"}}, ["value"]),
    ("vm_focus", t_focus, "Bring an app to the front, or give keyboard focus to one of its elements by path or id.",
     {"app": APP, "path": {"type": "string"}, "id": ID}, []),
    ("vm_open_app", t_open_app, "Launch or activate an app by name (\"TextEdit\") or bundle id.",
     {"name": {"type": "string"}}, ["name"]),
    ("vm_click", t_click, "Click at a screen point (points, top-left origin, same as AX frames).",
     {**XY, "button": {"type": "string", "enum": ["left", "right"]},
      "count": {"type": "integer", "description": "2 for double-click."},
      "modifiers": {"type": "string", "description": "e.g. cmd, shift+alt"},
      "from_screenshot": FROM_SHOT}, ["x", "y"]),
    ("vm_drag", t_drag, "Drag with the left button from (x,y) to (x2,y2).",
     {**XY, "x2": {"type": "number"}, "y2": {"type": "number"}, "from_screenshot": FROM_SHOT},
     ["x", "y", "x2", "y2"]),
    ("vm_scroll", t_scroll, "Scroll by lines. Negative dy scrolls content down. Optionally move the pointer to x,y first.",
     {"dy": {"type": "integer"}, "dx": {"type": "integer"}, **XY, "from_screenshot": FROM_SHOT}, []),
    ("vm_type", t_type, "Type text into whatever has keyboard focus. Newlines press Return.",
     {"text": {"type": "string"}}, ["text"]),
    ("vm_key", t_key,
     "Press keys: a combo like cmd+shift+n, a named key (return, escape, tab, up, f5), or a space-separated sequence.",
     {"keys": {"type": "string"}}, ["keys"]),
]
HANDLERS = {name: fn for name, fn, *_ in TOOLS}


def tool_list():
    return [
        {"name": n, "description": d,
         "inputSchema": {"type": "object", "properties": props, "required": req}}
        for n, _, d, props, req in TOOLS
    ]


# --------------------------------------------------------------------------- MCP stdio

def send(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def error(rid, code, message):
    send({"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}})


def handle(req):
    if not isinstance(req, dict):
        # JSON-RPC batches were removed from MCP; anything else is not a request.
        return error(None, -32600, "invalid request: expected a single JSON-RPC object")
    method, rid, params = req.get("method"), req.get("id"), req.get("params")
    if rid is None:  # notification
        return
    if not isinstance(method, str):
        return error(rid, -32600, "invalid request: method must be a string")
    if params is None:
        params = {}
    if not isinstance(params, dict):
        return error(rid, -32602, "invalid params: params must be an object")
    if method == "initialize":
        asked = params.get("protocolVersion")
        version = asked if asked in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0]
        result = {"protocolVersion": version,
                  "capabilities": {"tools": {}}, "serverInfo": SERVER_INFO}
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": tool_list()}
    elif method == "tools/call":
        name, args = params.get("name"), params.get("arguments")
        if args is None:
            args = {}
        if not isinstance(args, dict):
            return error(rid, -32602, "invalid params: arguments must be an object")
        fn = HANDLERS.get(name) if isinstance(name, str) else None
        if fn is None:
            return error(rid, -32602, f"unknown tool {name}")
        try:
            out = fn(args)
            content = out if isinstance(out, list) else [
                {"type": "text", "text": out if isinstance(out, str) else json.dumps(out, indent=1)}]
            result = {"content": content, "isError": False}
        except ToolError as e:
            result = {"content": [{"type": "text", "text": str(e)}], "isError": True}
        except Exception as e:  # keep the server alive on bugs
            result = {"content": [{"type": "text", "text": f"{type(e).__name__}: {e}"}], "isError": True}
    else:
        return error(rid, -32601, f"method not found: {method}")
    send({"jsonrpc": "2.0", "id": rid, "result": result})


def main():
    # Read bytes so a line that is not valid UTF-8 is a parse error, not a crash.
    for raw in sys.stdin.buffer:
        try:
            line = raw.decode("utf-8").strip()
            if not line:
                continue
            req = json.loads(line)
        except (UnicodeDecodeError, json.JSONDecodeError):
            error(None, -32700, "parse error")
            continue
        try:
            handle(req)
        except Exception as e:  # never let one bad message take the server down
            rid = req.get("id") if isinstance(req, dict) else None
            error(rid, -32603, f"internal error: {type(e).__name__}: {e}")


if __name__ == "__main__":
    main()
