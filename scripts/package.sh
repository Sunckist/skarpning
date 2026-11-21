#!/usr/bin/env bash
# Packages the app as build/Skärpning.dmg: the distribution build, named
# "Skärpning!.app", in a window that opens when the image is opened, with
# an arrow to a link to /Applications to drag it to.
#
# Run outside a sandbox: hdiutil needs the disk services, and the window
# is set up by scripting Finder (macOS asks once whether the terminal may
# control Finder).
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
WRITABLE="build/Skärpning-rw.dmg"
DMG="build/Skärpning.dmg"
WIDTH=600
HEIGHT=380

rm -rf "$STAGING" "$WRITABLE" "$DMG"
mkdir -p "$STAGING/.background"
# ditto keeps the signature and resources intact.
ditto "build/dist/Skärpning.app" "$STAGING/$APP_NAME"
ln -s /Applications "$STAGING/Applications"

swiftc -O -module-cache-path build/module-cache Tools/DMG/main.swift -o build/dmg-background
build/dmg-background "$STAGING/.background/background.png" "$WIDTH" "$HEIGHT"

# A writable image first, to set up the window, then a compressed copy.
hdiutil create -volname "$VOLUME" -srcfolder "$STAGING" -fs HFS+ -format UDRW -ov "$WRITABLE" >/dev/null
MOUNT="$(hdiutil attach -readwrite -noverify -noautoopen "$WRITABLE" | grep -o '/Volumes/.*$')"

osascript <<APPLESCRIPT
tell application "Finder"
    tell disk "$VOLUME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 200 + $WIDTH, 120 + $HEIGHT}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 112
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.png"
        set position of item "$APP_NAME" of container window to {150, 190}
        set position of item "Applications" of container window to {450, 190}
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT

# Open the window when the image is opened (works on HFS+).
bless --folder "$MOUNT" --openfolder "$MOUNT" 2>/dev/null || true
chmod -Rf go-w "$MOUNT" || true
sync
hdiutil detach "$MOUNT" >/dev/null

hdiutil convert "$WRITABLE" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
rm -f "$WRITABLE"
echo "Packaged $DMG"
