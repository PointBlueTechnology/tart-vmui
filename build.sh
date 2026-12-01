#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 PointBlue Technology — https://www.pointbluetech.com
# Build the guest helper and, if a VM name is given, install it into that running VM.
#   ./build.sh            build only
#   ./build.sh <vm-name>  build and install into that running Tart VM (name as in `tart list`)
set -eu
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 guest/vmui.swift -o build/vmui
echo "built build/vmui"
if [ $# -ge 1 ]; then
  tart exec -i "$1" /bin/sh -c 'mkdir -p ~/.local/bin && cat > ~/.local/bin/vmui && chmod +x ~/.local/bin/vmui' < build/vmui
  tart exec "$1" /Users/admin/.local/bin/vmui screen
fi
