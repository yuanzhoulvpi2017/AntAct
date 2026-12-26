#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
if [[ "${1:-}" == --help ]]; then
  echo 'run.sh                         只读预览浮窗'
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
if [[ "$#" == 0 ]]; then exec open "$out/AntAct Skyfall.app"; fi
exec "$out/probe" "$model" "$out" "$@"
