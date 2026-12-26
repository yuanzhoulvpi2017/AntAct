#!/bin/bash
set -eu
cd "$(dirname "$0")"
exec .venv/bin/python -u "${1:-backend.py}"
