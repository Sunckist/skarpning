#!/usr/bin/env bash
# Builds build/Sharpen.app with swiftc directly (no Xcode project needed;
# the Command Line Tools are enough).
#
# Usage: scripts/build.sh [debug|release]   (default: release)
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos14.0"
APP="build/Sharpen.app"
MODULE_CACHE="build/module-cache"

case "$CONFIG" in
  release) OPT_FLAGS=(-O -whole-module-optimization) ;;
  debug)   OPT_FLAGS=(-Onone -g) ;;
  *) echo "unknown config: $CONFIG" >&2; exit 2 ;;
esac

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$MODULE_CACHE"

shopt -s nullglob
SOURCES=(Sources/Core/*.swift Sources/App/*.swift)

swiftc "${OPT_FLAGS[@]}" \
  -swift-version 5 \
  -target "$TARGET" \
  -parse-as-library \
  -module-name Sharpen \
  -module-cache-path "$MODULE_CACHE" \
  "${SOURCES[@]}" \
  -o "$APP/Contents/MacOS/Sharpen"

cp Resources/Info.plist "$APP/Contents/Info.plist"
# Development builds load the model from build/models directly and reload
# it when it changes, so a newly trained model needs no rebuild.
plutil -insert SharpenModelPath -string "$PWD/build/models/Restoration.mlpackage" "$APP/Contents/Info.plist"

# The restoration model, if one has been trained and exported
# (scripts/train.sh export --name Restoration ...). Compiled at launch.
rm -rf "$APP/Contents/Resources/Restoration.mlpackage"
if [[ -d build/models/Restoration.mlpackage ]]; then
  cp -R build/models/Restoration.mlpackage "$APP/Contents/Resources/"
fi

# Ad-hoc signature. Without a stable signing identity macOS may ask for the
# screen recording permission again after a rebuild.
codesign --force --sign - "$APP" >/dev/null

echo "Built $APP ($CONFIG)"
