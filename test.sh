#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc Sources/CaptureFile.swift Sources/CaptureWorkspace.swift Tests/main.swift -o "$work/tests"
"$work/tests"
HOME="$work" ./build.sh
