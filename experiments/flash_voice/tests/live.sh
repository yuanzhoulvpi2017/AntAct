#!/bin/bash
# Run the working tree with the existing local Python runtime. No .app build.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 1 || -z "$1" ]]; then
  echo 'Usage: bash tests/live.sh <bundle-id>  # pass a single task on stdin' >&2
  exit 2
fi
umask 077
out="$(cd ../.. && pwd)/.tools/flash"
runtime="$out/AntAct.app/Contents/Resources/python"
if [[ ! -x "$runtime/bin/python3.12" ]]; then
  echo 'Missing local AntAct Python runtime.' >&2
  exit 2
fi
mkdir -p "$out/live-check"
run="$(mktemp -d "$out/live-check/session.XXXXXXXX")"
trap 'rm -f -- "$run/AntAct" "$run/python" "$run/voice"' EXIT
ln -s "$runtime" "$run/python"
ln -s "$PWD" "$run/voice"
swiftc -swift-version 5 -parse-as-library -D LOCAL_AGENT -module-cache-path "$out/modules" \
  -target "$(uname -m)-apple-macosx26.0" ../accessibility/AXCatalog.swift \
  client/Core/*.swift client/Desktop/*.swift tests/swift/LiveDesktop.swift -o "$run/AntAct"
codesign --force --sign "${ANTACT_SIGN_IDENTITY:-Apple Development:}" --timestamp=none \
  --identifier com.antact.voice.local "$run/AntAct"
echo "Trace: $run/trace/steps.jsonl" >&2
ANTACT_PROBE_TOOLS="$run/tools.jsonl" "$run/AntAct" "$1" "$run/trace"
