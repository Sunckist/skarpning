#!/usr/bin/env bash
# Builds and runs the offline quality check (Tools/Eval). Needs GPU access.
#
# Usage: scripts/eval.sh [--sweep] [--no-ocr] [--out DIR] [--set name=value ...]
set -euo pipefail

cd "$(dirname "$0")/.."

mkdir -p build/eval build/module-cache

swiftc -O \
  -swift-version 5 \
  -target "$(uname -m)-apple-macos14.0" \
  -module-name SharpenEval \
  -module-cache-path build/module-cache \
  Sources/Core/*.swift Tools/Shared/*.swift Tools/Eval/*.swift \
  -o build/eval/sharpen-eval

build/eval/sharpen-eval "$@"
