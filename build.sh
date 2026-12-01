#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 PointBlue Technology — https://www.pointbluetech.com
# Build the guest helper and, if a VM name is given, install it into that running VM.
#   ./build.sh            build only
#   ./build.sh <vm-name>  build and install into that running Tart VM (name as in `tart list`)
# The helper goes to ~/.local/bin/vmui of the VM user the guest agent runs as, or to
# VMUI_HELPER if set (the same variable the MCP server reads).
set -eu
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 guest/vmui.swift -o build/vmui
echo "built build/vmui ($(build/vmui version))"
if [ $# -ge 1 ]; then
  dest="${VMUI_HELPER:-}"
  if [ -z "$dest" ]; then
    dest="$(tart exec "$1" /bin/sh -c 'printf %s "$HOME"')/.local/bin/vmui"
  fi
  tart exec -i "$1" /bin/sh -c 'mkdir -p "$(dirname "$1")" && cat > "$1" && chmod +x "$1"' sh "$dest" < build/vmui
  echo "installed into $1 at $dest"
  tart exec "$1" "$dest" screen
fi
