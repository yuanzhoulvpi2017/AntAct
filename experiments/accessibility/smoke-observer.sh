#!/usr/bin/env bash
# On the Mac, send synthetic phrases through the real endpoint detector and A.
# No desktop access, live microphone, B requests or OS actions.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 5 ../screen_caption/Microphone.swift SyntheticSpeech.swift -o "$tmp/encode"
clips=()
for phrase in '打开浏览器，搜索B站' '打开浏览器' '嗯，好的' '然后搜索B站' \
  '改成C站' '停一下' '打开计算器' '然后计算八十九乘七十八等于多少' '取消' '停下' \
  '请取消当前任务' '停止执行' '不要停'; do
  base="$tmp/clip-${#clips[@]}"
  say -v Tingting -r 205 -o "$base.aiff" "$phrase"
  afconvert "$base.aiff" "$base.wav" -d LEI16@16000 -f WAVE -c 1
  clips+=("$base.wav")
done
"$tmp/encode" "${clips[@]}" > "$tmp/audio"
python3 - "$tmp/audio" > "$tmp/packets" <<'PY'
import json, sys
goals = ["", "", "打开浏览器", "打开浏览器", "搜索B站", "搜索C站", "", "打开计算器"] + ["打开时钟"] * 5
with open(sys.argv[1]) as source:
    for index, line in enumerate(source, 1):
        print(json.dumps(dict(id=index, audio=line.strip(), goal=goals[index-1]), ensure_ascii=False))
PY
cat >> "$tmp/packets" <<'JSON'
{"id":14,"goal":"在B站搜索旅行","text":"先别停，继续做刚才的"}
{"id":15,"goal":"在B站搜索旅行","text":"别搜了"}
{"id":16,"goal":"在B站搜索旅行","text":"搜索取消订单的流程"}
{"id":17,"goal":"在B站搜索旅行","text":"把刚才要搜的换成春天"}
{"id":18,"goal":"在B站搜索旅行","text":"他刚才说打开浏览器"}
{"id":19,"goal":"在B站搜索旅行","text":"我想知道怎么打开计算器"}
{"id":20,"goal":"","text":"打开浏览器，进入B站，然后搜索编程教程"}
{"id":21,"goal":"","text":"把把窗口关了"}
{"id":22,"goal":"继续计算刚才的数字","text":"算了取消吧关闭计算器关闭地图还有关闭天气"}
{"id":23,"goal":"打开地图","text":"请取消当前任务"}
{"id":24,"goal":"","text":"不要关闭计算器"}
JSON
ssh -T -o BatchMode=yes ubuntu 'cd ~/project/AntAct && bash experiments/screen_caption/worker.sh --observer' \
  < "$tmp/packets" > "$tmp/events"
python3 - "$tmp/events" <<'PY'
import json, sys
expected = "NEW NEW WAIT APPEND APPEND STOP NEW APPEND STOP STOP STOP STOP WAIT".split()
expected += "WAIT STOP NEW APPEND WAIT WAIT NEW NEW NEW STOP WAIT".split()
seen = {}
with open(sys.argv[1]) as stream:
    for line in stream:
        if not line.startswith("ANTACT "):
            continue
        item = json.loads(line[len("ANTACT "):])
        if "done" in item:
            n = item["id"]
            seen[n] = item.get("intent")
            print(n, item.get("text", ""), seen[n], "expected", expected[n-1], item["ms"], "ms")
if len(seen) != len(expected):
    sys.exit("Missing A responses")
matches = sum(seen[n] == desired for n, desired in enumerate(expected, 1))
print("Matching intents", matches, "/", len(expected))
if matches != len(expected):
    sys.exit("Review the mismatched transcripts above")
PY
