#!/usr/bin/env bash
# Mac only. Uses synthetic audio and a single SSH worker, no live recording.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
if [[ $# -gt 1 || ( $# == 1 && "$1" != --execute ) ]]; then
  echo "Usage: bash smoke.sh [--execute]" >&2
  exit 2
fi
swiftc -swift-version 5 ../screen_caption/Microphone.swift SyntheticSpeech.swift -o "$tmp/encode"
swiftc -swift-version 5 CalculatorAX.swift CalculatorCommand.swift TestVoiceCommand.swift -o "$tmp/check"
clips=()
for phrase in '打开计算器，然后计算八十九乘七十八等于多少' '打开计算器' \
  '然后计算八十九乘七十八等于多少' '七乘八等于多少' '今天天气怎么样' \
  '不要打开计算器' '打开计算器，帮我算十二加三十四' '八十九乘以七十八等于多少'; do
  base="$tmp/${#clips[@]}"
  say -v Tingting -r 205 -o "$base.aiff" "$phrase"
  afconvert "$base.aiff" "$base.wav" -d LEI16@16000 -f WAVE -c 1
  clips+=("$base.wav")
done
"$tmp/encode" "${clips[@]}" > "$tmp/audio"
ssh -T -o BatchMode=yes ubuntu 'cd ~/project/AntAct && bash experiments/screen_caption/worker.sh --calculator' \
  < "$tmp/audio" > "$tmp/events"
"$tmp/check" "$@" < "$tmp/events"
