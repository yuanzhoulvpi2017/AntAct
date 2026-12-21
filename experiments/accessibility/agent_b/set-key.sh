#!/usr/bin/env bash
# Run on Ubuntu from an interactive terminal. Never accept a secret as an argument.
set +x
set -euo pipefail
umask 077
dir="$HOME/.config/antact"
mkdir -p -- "$dir"
[[ -d "$dir" && ! -L "$dir" && -O "$dir" ]] || exit 1
chmod 700 "$dir"
IFS= read -r -s -p 'DeepSeek API key (hidden): ' key
printf '\n'
[[ "$key" =~ ^sk-[a-zA-Z0-9_-]{20,128}$ ]] || { echo "Invalid key format" >&2; exit 1; }
tmp="$(mktemp "$dir/.new.XXXXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
printf 'DEEPSEEK_API_KEY=%s\n' "$key" > "$tmp"
unset key
mv -fT -- "$tmp" "$dir/deepseek.env"
echo "Updated the private configuration. Restart B to use it."
