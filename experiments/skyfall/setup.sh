#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -m)" != arm64 || "$(uname -s)" != Darwin || "$(sw_vers -productVersion | cut -d. -f1)" -lt 27 ]]; then
  echo "Requires Apple Silicon, macOS 27+ and a macOS 27 Swift SDK" >&2
  exit 1
fi

out="$(cd ../.. && pwd)/.tools/skyfall"
mkdir -p "$out"
upstream="$out/upstream"
rev=04da3e61e0dccfdb36538f21469e06a00a274afe
if [[ ! -e "$upstream" ]]; then
  git init -q "$upstream"
fi
if ! git -C "$upstream" cat-file -e "$rev^{commit}" 2>/dev/null; then
  git -C "$upstream" fetch --depth=1 https://github.com/PycKamil/skyfall.git "$rev"
fi
# Build only the two libraries, without the upstream app, updater or voice stack.
src="$(mktemp -d "$out/src.XXXXXX")"
trap 'rm -rf "$src"' EXIT
git -C "$upstream" archive "$rev" swift/Sources/SkyfallCore swift/Sources/SkyfallLiteRT | tar -x -C "$src"
python3 runtime.py "$out"
common=(-target arm64-apple-macosx27.0 -module-cache-path "$out/ModuleCache" -I "$out" -parse-as-library)
for module in SkyfallLiteRT SkyfallCore; do
  sources=()
  while IFS= read -r path; do sources+=("$path"); done < <(find "$src/swift/Sources/$module" -name '*.swift' | sort)
  swiftc -swift-version 6 "${common[@]}" -whole-module-optimization -emit-module -emit-library -static \
    -module-name "$module" -emit-module-path "$out/$module.swiftmodule" -o "$out/lib$module.a" "${sources[@]}"
done
swiftc -swift-version 5 "${common[@]}" -L "$out" -lSkyfallCore -lSkyfallLiteRT \
  ../accessibility/AXCatalog.swift Probe.swift PreviewPanel.swift -o "$out/probe"
swiftc -swift-version 5 -D TEST_PROBE "${common[@]}" -L "$out" -lSkyfallCore -lSkyfallLiteRT \
  ../accessibility/AXCatalog.swift Probe.swift TestProbe.swift -o "$out/test-probe"
"$out/test-probe"
source ./model.sh
app="$out/AntAct Skyfall.app"
mkdir -p "$app/Contents/MacOS"
cp "$out/probe" "$app/Contents/MacOS/AntActSkyfall"
python3 - "$app/Contents/Info.plist" "${model#"$HOME"/}" <<'PY'
import plistlib, sys

with open(sys.argv[1], "wb") as stream:
    plistlib.dump(dict(
        CFBundleName="AntAct Skyfall",
        CFBundleIdentifier="com.antact.skyfall.preview",
        CFBundleExecutable="AntActSkyfall",
        CFBundlePackageType="APPL",
        CFBundleVersion="1",
        LSMinimumSystemVersion="27.0",
        LSUIElement=True,
        SkyfallModel=sys.argv[2],
    ), stream)
PY
codesign --force --sign - "$app"
if [[ "${1:-}" == --build-only ]]; then exit 0; fi
mkdir -p "$(dirname "$model")"
if [[ ! -f "$model" ]]; then
  curl -fLSs --retry 3 --connect-timeout 15 -C - -o "$model.part" \
    "https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai/resolve/$revision/$(basename "$model")"
  echo "$digest  $model.part" | shasum -a 256 -c -
  mv "$model.part" "$model"
else
  echo "$digest  $model" | shasum -a 256 -c -
fi
