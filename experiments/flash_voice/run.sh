#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="$(cd ../.. && pwd)/.tools/flash"
app="$out/AntAct Voice.app"
bin="$app/Contents/MacOS/AntActVoice"
mkdir -p "$app/Contents/MacOS"
options=(-swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx26.0" -module-cache-path "$out/modules")
sources=(../screen_caption/Microphone.swift VoiceInput.swift)
if [[ "${1:-}" == --check-echo ]]; then
  swiftc "${options[@]}" "${sources[@]}" EchoCheck.swift -o "$out/check-echo"
  exec "$out/check-echo"
fi
sources+=(Dictation.swift Connection.swift Dialogue.swift ReplyMarkdown.swift PanelLayout.swift)
export UV_PROJECT_ENVIRONMENT="$out/browser"
if [[ "${1:-}" != --test && ( ! -x "$out/browser/bin/python" || browser/uv.lock -nt "$out/browser/.installed" || browser/pyproject.toml -nt "$out/browser/.installed" ) ]]; then
  uv sync --project browser --frozen --python 3.11
  touch "$out/browser/.installed"
fi
if [[ "${1:-}" == --install-extension ]]; then
  exec "$out/browser/bin/python" browser/install.py
fi
if [[ "${1:-}" == --test-extension ]]; then
  export PLAYWRIGHT_BROWSERS_PATH="$out/test-browsers"
  "$out/browser/bin/python" -m playwright install chromium --no-shell --no-remove
  exec "$out/browser/bin/python" browser/test_shared.py
fi
if [[ "${1:-}" == --test || "${1:-}" == --test-browser ]]; then
  swiftc "${options[@]}" ../screen_caption/{Microphone,TestMicrophone}.swift -o "$out/test-mic"
  "$out/test-mic"
  swiftc "${options[@]}" "${sources[@]}" Test.swift -o "$out/test-voice"
  "$out/test-voice"
  if [[ "$1" == --test-browser ]]; then
    "$out/browser/bin/python" browser/test_driver.py
    cp browser/driver.py browser/fixture.py "$out/"
    "$out/test-voice" --browser
  fi
  exit
fi
sources+=(Panel.swift VoiceView.swift ReplyView.swift Preview.swift AgentKey.swift)
if [[ ! -x "$bin" || $(find "${sources[@]}" browser/driver.py run.sh -newer "$bin" -print -quit) ]]; then
  swiftc "${options[@]}" "${sources[@]}" -o "$bin"
  mkdir -p "$app/Contents/Resources"
  cp browser/driver.py "$app/Contents/Resources/"
  python3 - "$app/Contents/Info.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],"wb") as f:
    plistlib.dump(dict(CFBundleIdentifier="com.antact.flash-voice",CFBundleExecutable="AntActVoice",
        CFBundleName="AntAct Voice",CFBundlePackageType="APPL",CFBundleVersion="1",LSUIElement=True,
        NSMicrophoneUsageDescription="在本机连续听写，麦克风音频只在 Mac 上处理。",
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
