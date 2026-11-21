#!/usr/bin/env bash
# Packages the app as build/Skärpning.dmg: the distribution build, named
# "Skärpning!.app", in a window with an arrow to a link to /Applications to
# drag it to. The window layout is written by dmgbuild (Tools/DMG/settings.py,
# installed by scripts/train.sh setup), without scripting Finder.
#
# Run outside a sandbox: creating disk images needs the system's disk
# services.
#
# The app is signed with the self-signed "Sharpen Development" identity
# (or ad hoc), not a Developer ID, so on other Macs Gatekeeper blocks the
# first start: open it with right click > Open, or allow it under System
# Settings > Privacy & Security.
set -euo pipefail

cd "$(dirname "$0")/.."

scripts/build.sh dist

VOLUME="Skärpning!"
APP_NAME="Skärpning!.app"
STAGING="build/dmg"
DMG="build/Skärpning.dmg"
WIDTH=600
HEIGHT=380

rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
# ditto keeps the signature and resources intact.
ditto "build/dist/Skärpning.app" "$STAGING/$APP_NAME"

swiftc -O -module-cache-path build/module-cache Tools/DMG/main.swift -o build/dmg-background
build/dmg-background "$STAGING/background.png" "$WIDTH" "$HEIGHT"

# dmgbuild writes the window layout into the image itself.
.venv/bin/dmgbuild -s Tools/DMG/settings.py \
  -D app="$STAGING/$APP_NAME" -D background="$STAGING/background.png" \
  "$VOLUME" "$DMG" >/dev/null
rm -rf "$STAGING"
echo "Packaged $DMG"
