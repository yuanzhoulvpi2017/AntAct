#!/usr/bin/env bash
# Launch locally on the Mac. The Ubuntu side runs only for this SSH session.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
cache="$HOME/Library/Caches/AntAct"
mkdir -p "$cache"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx15.0" \
  Caption.swift Microphone.swift "$PWD/Diagnostics.swift" \
  ../accessibility/CalculatorAX.swift ../accessibility/CalculatorCommand.swift \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist -o "$cache/antact-caption"
exec "$cache/antact-caption" "$@"
