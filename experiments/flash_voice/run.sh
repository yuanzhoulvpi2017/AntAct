#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="$(cd ../.. && pwd)/.tools/flash"
# Both launch paths use the same signed local client, Python and models.
# Keep the remote developer client available explicitly with --ssh.
case "${1:-}" in
  ""|--build|--check-panel|--preview)
    python3 macos/package.py --app-only
    local_app="$out/AntAct.app"
    case "${1:-}" in
      --build) exit 0 ;;
      --preview)
        mkdir -p "$out/previews"
        export ANTACT_PREVIEW="$out/previews" ;;
      --check-panel) ;;
      *) exec open "$local_app" ;;
    esac
    exec "$local_app/Contents/MacOS/AntAct" --check-panel ;;
  --ssh) shift ;;
  --test|--test-maps|--test-desktop|--test-drawing|--check-echo|--install-extension|--test-extension|--test-browser) ;;
  *) echo "未知选项 $1" >&2; exit 2 ;;
esac
app="$out/AntAct Voice.app"
bin="$app/Contents/MacOS/AntActVoice"
mkdir -p "$out"
options=(-swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx26.0" -module-cache-path "$out/modules")
sources=(../screen_caption/Microphone.swift client/Audio/VoiceInput.swift)
if [[ "${1:-}" == --check-echo ]]; then
  swiftc "${options[@]}" "${sources[@]}" tests/swift/EchoCheck.swift -o "$out/check-echo"
  exec "$out/check-echo"
fi
desktop=(../accessibility/AXCatalog.swift client/Core/*.swift client/Desktop/*.swift)
if [[ "${1:-}" == --test || "${1:-}" == --test-maps || "${1:-}" == --test-desktop || "${1:-}" == --test-drawing ]]; then
  swiftc "${options[@]}" "${desktop[@]}" tests/swift/TestDesktop.swift -o "$out/test-desktop"
  if [[ "$1" == --test-maps ]]; then exec "$out/test-desktop" --maps; fi
  if [[ "$1" == --test-desktop || "$1" == --test-drawing ]]; then
    fixture="$out/Desktop Fixture.app/Contents"
    mkdir -p "$fixture/MacOS"
    cp "$out/test-desktop" "$fixture/MacOS/Fixture"
    python3 - "$fixture/Info.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],"wb") as f:
    plistlib.dump(dict(CFBundleIdentifier="com.antact.test.desktop",CFBundleExecutable="Fixture",
                      CFBundleName="Desktop Fixture",CFBundlePackageType="APPL"),f)
PY
    codesign --force --sign - "$fixture/.."
    if [[ "$1" == --test-drawing ]]; then
      python3 -B -c 'from tests.strokes import EXAMPLE; from agent.desktop.paths import compile_strokes; import json; print(json.dumps(compile_strokes(EXAMPLE)))' > "$out/test-sketch.json"
      exec "$out/test-desktop" "$fixture/MacOS/Fixture" "$out/test-sketch.json"
    fi
    exec "$out/test-desktop" "$fixture/MacOS/Fixture"
  fi
  "$out/test-desktop"
fi
sources+=(client/Audio/Dictation.swift "${desktop[@]}")
export UV_PROJECT_ENVIRONMENT="$out/browser"
if [[ "${1:-}" != --test && ( ! -x "$out/browser/bin/python" || browser/uv.lock -nt "$out/browser/.installed" || browser/pyproject.toml -nt "$out/browser/.installed" ) ]]; then
  uv sync --project browser --frozen --python 3.11
  touch "$out/browser/.installed"
fi
if [[ "${1:-}" == --install-extension ]]; then
  exec "$out/browser/bin/python" browser/install.py "${@:2}"
fi
if [[ "${1:-}" == --test-extension ]]; then
  export PLAYWRIGHT_BROWSERS_PATH="$out/test-browsers"
  "$out/browser/bin/python" -m playwright install chromium --no-shell --no-remove
  exec "$out/browser/bin/python" browser/test_shared.py
fi
if [[ "${1:-}" == --test || "${1:-}" == --test-browser ]]; then
  swiftc "${options[@]}" ../screen_caption/{Microphone,TestMicrophone}.swift -o "$out/test-mic"
  "$out/test-mic"
  swiftc "${options[@]}" "${sources[@]}" client/UI/ReplyMarkdown.swift client/UI/PanelLayout.swift tests/swift/Test.swift -o "$out/test-voice"
  "$out/test-voice"
  if [[ "$1" == --test-browser ]]; then
    "$out/browser/bin/python" browser/test_driver.py
    cp browser/driver.py browser/fixture.py "$out/"
    "$out/test-voice" --browser
  fi
  exit
fi
mkdir -p "$app/Contents/MacOS"
sources+=(client/UI/*.swift)
if [[ ! -x "$bin" || $(find "${sources[@]}" browser/driver.py models.json run.sh -newer "$bin" -print -quit) ]]; then
  swiftc "${options[@]}" "${sources[@]}" -o "$bin"
  mkdir -p "$app/Contents/Resources/voice"
  cp models.json "$app/Contents/Resources/voice/"
  cp browser/driver.py "$app/Contents/Resources/"
  python3 - "$app/Contents/Info.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],"wb") as f:
    plistlib.dump(dict(CFBundleIdentifier="com.antact.flash-voice",CFBundleExecutable="AntActVoice",
        CFBundleName="AntAct Voice",CFBundlePackageType="APPL",CFBundleVersion="1",LSUIElement=True,
        NSMicrophoneUsageDescription="在本机连续听写，麦克风音频只在 Mac 上处理。",
        NSSpeechRecognitionUsageDescription="使用 Mac 本机中文听写。定稿文字会发送给所选模型服务商。"),f)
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
