#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
files=(backend.py models.json agent/*.py agent/desktop/*.py probe.py worker.sh pyproject.toml uv.lock)
COPYFILE_DISABLE=1 tar --no-xattrs -cf - "${files[@]}" | ssh -T -o BatchMode=yes ubuntu 'set -eu; umask 077; mkdir -p ~/project/AntAct-flash; cd ~/project/AntAct-flash; tar xf -; export PATH="$HOME/miniconda3/bin:$HOME/.local/bin:$PATH"; uv sync --frozen --python 3.12'
if [[ "${1:-}" == --test ]]; then
  ssh -T -o BatchMode=yes ubuntu 'cd ~/project/AntAct-flash && bash worker.sh probe.py'
fi
