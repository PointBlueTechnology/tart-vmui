#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 PointBlue Technology — https://www.pointbluetech.com
"""Call vmui MCP tools from the command line, through the real MCP protocol.

  python3 mcp_call.py list                       # list tools
  python3 mcp_call.py vm_list_apps
  python3 mcp_call.py vm_ax_find '{"app":"TextEdit","role":"button"}'
  python3 mcp_call.py vm_screenshot '{}' --save shot.jpg

Several calls in one server session: separate them with `--`, e.g.
  python3 mcp_call.py vm_screenshot '{}' -- vm_click '{"x":100,"y":80,"from_screenshot":true}'
"""

import base64
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    argv = sys.argv[1:]
    save = None
    if "--save" in argv:
        i = argv.index("--save")
        save = argv[i + 1]
        del argv[i:i + 2]
    calls, cur = [], []
    for a in argv + ["--"]:
        if a == "--":
            if cur:
                calls.append(cur)
            cur = []
        else:
            cur.append(a)

    p = subprocess.Popen([sys.executable, os.path.join(HERE, "vmui_mcp.py")],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    n = 0

    def rpc(method, params=None):
        nonlocal n
        n += 1
        p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params or {}}) + "\n")
        p.stdin.flush()
        return json.loads(p.stdout.readline())

    init = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                              "clientInfo": {"name": "mcp_call", "version": "0"}})
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
    p.stdin.flush()
    assert "result" in init, init

    rc = 0
    for call in calls:
        name, args = call[0], json.loads(call[1]) if len(call) > 1 else {}
        if name == "list":
            for t in rpc("tools/list")["result"]["tools"]:
                print(f"{t['name']}: {t['description'][:90]}")
            continue
        res = rpc("tools/call", {"name": name, "arguments": args})
        if "error" in res:
            print(f"[{name}] PROTOCOL ERROR {res['error']}")
            rc = 1
            continue
        r = res["result"]
        tag = "ERROR" if r.get("isError") else "ok"
        print(f"[{name}] {tag}")
        rc |= 1 if r.get("isError") else 0
        for c in r["content"]:
            if c["type"] == "text":
                print(c["text"])
            elif c["type"] == "image":
                data = base64.b64decode(c["data"])
                if save:
                    with open(save, "wb") as f:
                        f.write(data)
                    print(f"(image {len(data)} bytes saved to {save})")
                else:
                    print(f"(image {len(data)} bytes, {c['mimeType']})")
    p.stdin.close()
    p.wait(timeout=10)
    sys.exit(rc)


if __name__ == "__main__":
    main()
