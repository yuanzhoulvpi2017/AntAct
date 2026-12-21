#!/bin/bash
# Run on macOS, then copy fixtures/ to the Linux test host.
set -eu
cd "$(dirname "$0")"
mkdir -p fixtures
say -v Tingting -o fixtures/first.wav --data-format=LEI16@16000 '今天下午三点，我们在图书馆见面。'
say -v Tingting -o fixtures/second.wav --data-format=LEI16@16000 '计划变了，我们在公园见面。'
say -v Tingting -o fixtures/third.wav --data-format=LEI16@16000 '最后确定，我们在咖啡厅见面。'
