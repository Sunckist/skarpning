#!/usr/bin/env bash
# Builds build/Skärpning.app with swiftc directly (no Xcode project needed;
# the Command Line Tools are enough).
#
# Usage: scripts/build.sh [debug|release|dist]   (default: release)
#
# dist builds build/dist/Skärpning.app for distribution (see
# scripts/package.sh): optimized, with the default model from Models/ and
# without the path to the development models in build/models.
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos14.0"
APP="build/Skärpning.app"
[[ "$CONFIG" == dist ]] && APP="build/dist/Skärpning.app"
MODULE_CACHE="build/module-cache"

case "$CONFIG" in
  release|dist) OPT_FLAGS=(-O -whole-module-optimization) ;;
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

# The app icon, drawn by the same code as the Dock icon at run time, as an
# .icns file for Finder, Spotlight and Raycast.
swiftc -O -swift-version 5 -target "$TARGET" -module-name MakeIcon -module-cache-path "$MODULE_CACHE" \
  Sources/App/AppIcon.swift Tools/Icon/main.swift -o build/make-icon
build/make-icon "$APP/Contents/Resources/AppIcon.icns"
# Development builds load the model from build/models directly and reload
# it when it changes, so a newly trained model needs no rebuild.
if [[ "$CONFIG" != dist ]]; then
  plutil -insert SharpenModelPath -string "$PWD/build/models/Restoration.mlpackage" "$APP/Contents/Info.plist"
fi

# The restoration model: one trained and exported locally
# (scripts/train.sh export --name Restoration ...) if there is one, else
# the default of the models in the repository (Models/).
DEFAULT_MODEL="large-real"
rm -rf "$APP/Contents/Resources/Restoration.mlpackage"
if [[ "$CONFIG" != dist && -d build/models/Restoration.mlpackage ]]; then
  cp -R build/models/Restoration.mlpackage "$APP/Contents/Resources/"
else
  cp -R "Models/$DEFAULT_MODEL.mlpackage" "$APP/Contents/Resources/Restoration.mlpackage"
fi

# macOS ties the screen recording permission to the code signature. With
# the identity from scripts/make-signing-identity.sh it survives rebuilds;
# an ad-hoc signature changes with every build.
IDENTITY="Sharpen Development"
if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  codesign --force --sign "$IDENTITY" "$APP" >/dev/null
else
  echo "note: no '$IDENTITY' certificate, signing ad hoc (see scripts/make-signing-identity.sh)" >&2
  codesign --force --sign - "$APP" >/dev/null
fi

echo "Built $APP ($CONFIG)"
