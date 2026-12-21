#!/usr/bin/env bash
# Launch locally on the Mac. The Ubuntu side runs only for this SSH session.
set -euo pipefail
cd "$(dirname "$0")"
cache="$HOME/Library/Caches/AntAct"
mkdir -p "$cache"
swiftc -swift-version 5 Caption.swift -o "$cache/antact-caption"
exec "$cache/antact-caption" "$@"
