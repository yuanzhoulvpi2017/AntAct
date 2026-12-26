#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="$(cd ../.. && pwd)/.tools/flash"
app="$out/AntAct Voice.app"
bin="$app/Contents/MacOS/AntActVoice"
mkdir -p "$app/Contents/MacOS"
options=(-swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx26.0" -module-cache-path "$out/modules")
sources=(../screen_caption/Microphone.swift ../accessibility/AXRecorder.swift Dictation.swift Connection.swift Dialogue.swift)
if [[ "${1:-}" == --test ]]; then
  swiftc "${options[@]}" ../screen_caption/{Microphone,TestMicrophone}.swift -o "$out/test-mic"
  "$out/test-mic"
  swiftc "${options[@]}" "${sources[@]}" Test.swift -o "$out/test-voice"
  "$out/test-voice"
  exit
fi
if [[ ! -x "$bin" || $(find "${sources[@]}" Panel.swift VoiceView.swift Preview.swift run.sh -newer "$bin" -print -quit) ]]; then
  swiftc "${options[@]}" "${sources[@]}" Panel.swift VoiceView.swift Preview.swift -o "$bin"
  python3 - "$app/Contents/Info.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],"wb") as f:
    plistlib.dump(dict(CFBundleIdentifier="com.antact.flash-voice",CFBundleExecutable="AntActVoice",
        CFBundleName="AntAct Voice",CFBundlePackageType="APPL",CFBundleVersion="1",LSUIElement=True,
        NSMicrophoneUsageDescription="开启连续听写。仅勾选千问复核后将音频发往你的 Ubuntu。",
        NSSpeechRecognitionUsageDescription="使用 Mac 本机中文听写。定稿文字会发送给 DeepSeek。"),f)
PY
  codesign --force --sign - "$app"
fi
case "${1:-}" in
  --build) ;;
  --preview)
    mkdir -p "$out/previews"
    export ANTACT_PREVIEW="$out/previews"
    exec "$bin" --check-panel ;;
  --check-panel) exec "$bin" --check-panel ;;
  *) exec open "$app" ;;
esac
