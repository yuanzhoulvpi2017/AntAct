#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
cache="$HOME/Library/Caches/AntAct"
screen="$(cd ../screen_caption && pwd)"
mkdir -p "$cache"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx15.0" \
  AXPanel.swift AXRecorder.swift "$PWD/AXCatalog.swift" AXDialogue.swift AXSession.swift AXTransport.swift \
  ../screen_caption/Microphone.swift "$screen/Diagnostics.swift" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker ../screen_caption/Info.plist \
  -o "$cache/antact-ax"
exec "$cache/antact-ax"
