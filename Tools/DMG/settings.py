# dmgbuild settings for build/Skärpning.dmg (see scripts/package.sh).
#
# dmgbuild writes the Finder window layout (.DS_Store) into the image
# itself, so no Finder scripting is needed. Defines passed with -D:
#   app         the app bundle to put in the image
#   background  the window's background image (Tools/DMG/main.swift)

import os.path
import unicodedata

app = defines["app"]
# HFS+ stores names decomposed (NFD), so the "ä" in the layout must be too,
# or Finder does not match the name and puts the icon in a default place.
app_name = unicodedata.normalize("NFD", os.path.basename(app))

format = "UDZO"
compression_level = 9
filesystem = "HFS+"
size = None

files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(app, "Contents", "Resources", "AppIcon.icns")

background = defines["background"]
# Room for the 600 x 380 background below the title bar, and for the path
# bar that Finder shows if the user has it on (an image cannot turn it off).
window_rect = ((200, 120), (600, 430))
default_view = "icon-view"
show_toolbar = False
show_status_bar = False
show_pathbar = False
show_sidebar = False
show_tab_view = False
arrange_by = None
icon_size = 112
text_size = 13
# Positions of the icon centers, matching the arrow in the background.
icon_locations = {
    app_name: (150, 190),
    "Applications": (450, 190),
}
