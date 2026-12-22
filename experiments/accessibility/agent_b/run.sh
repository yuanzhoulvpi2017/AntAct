#!/usr/bin/env bash
set +x
set -euo pipefail
cd -- "$(dirname -- "$0")"
ulimit -c 0
invalid_key() {
  printf '%s\n' '{"error":"密钥配置异常"}'
  exit 1
}
config="$HOME/.config/antact/deepseek.env"
if [[ -e "$config" || -L "$config" ]]; then
  [[ -f "$config" && ! -L "$config" && -O "$config" ]] || invalid_key
  case "$(stat -c %a -- "$config")" in
    400|600) ;;
    *) invalid_key ;;
  esac
  mapfile -t settings < "$config"
  [[ ${#settings[@]} == 1 && ${settings[0]} == DEEPSEEK_API_KEY=* ]] || invalid_key
  DEEPSEEK_API_KEY="${settings[0]#DEEPSEEK_API_KEY=}"
  unset settings
fi
[[ -n "${DEEPSEEK_API_KEY:-}" ]] || invalid_key
export DEEPSEEK_API_KEY
if [[ ${1:-} == --smoke ]]; then
  shift
  exec .venv/bin/python -u smoke.py "$@"
fi
exec .venv/bin/python -u main.py
