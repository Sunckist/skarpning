#!/usr/bin/env bash
# Packages the app as build/Skärpning.dmg: the distribution build, named
# "Skärpning!.app", next to a link to /Applications to drag it to.
#
# The app is signed with the self-signed "Sharpen Development" identity
# (or ad hoc), not a Developer ID, so on other Macs Gatekeeper blocks the
# first start: open it with right click > Open, or allow it under System
# Settings > Privacy & Security.
set -euo pipefail

cd "$(dirname "$0")/.."

scripts/build.sh dist

STAGING="build/dmg"
DMG="build/Skärpning.dmg"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
# ditto keeps the signature and resources intact.
ditto "build/dist/Skärpning.app" "$STAGING/Skärpning!.app"
ln -s /Applications "$STAGING/Applications"

hdiutil create -volname "Skärpning!" -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
echo "Packaged $DMG"
