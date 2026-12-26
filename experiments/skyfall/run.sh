#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
if [[ "${1:-}" == --help ]]; then
  echo 'run.sh                         单任务 Pilot，默认离线演练'
  echo 'run.sh --practice              用真实模型运行模拟桌面回归'
  echo 'run.sh "打开计算器"              单次纯文字推理'
  echo 'run.sh --front "点击重新加载"     读取前台 AX 控件并建议下一步'
  echo 'run.sh --point image.png 保存    从图片定位控件'
  echo 'run.sh --jsonl                  从标准输入逐行读取任务'
  exit 0
fi
source "$here/model.sh"
out="$(cd "$here/../.." && pwd)/.tools/skyfall"
if [[ ! -x "$out/probe" || ! -f "$model" ]]; then
  echo "Run bash experiments/skyfall/setup.sh first." >&2
  exit 1
fi
if [[ "$#" == 0 ]]; then exec open "$out/AntAct Pilot.app"; fi
if [[ "$1" == --practice ]]; then exec "$out/test-pilot" "$model" "$out"; fi
exec "$out/probe" "$model" "$out" "$@"
