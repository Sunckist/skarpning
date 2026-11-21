# dmgbuild settings for build/Skärpning.dmg (see scripts/package.sh).
#
# dmgbuild writes the Finder window layout (.DS_Store) into the image
# itself, so no Finder scripting is needed. Defines passed with -D:
#   app         the app bundle to put in the image
#   background  the window's background image (Tools/DMG/main.swift)

import os.path

app = defines["app"]
app_name = os.path.basename(app)

format = "UDZO"
compression_level = 9
filesystem = "HFS+"
size = None

files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(app, "Contents", "Resources", "AppIcon.icns")

background = defines["background"]
window_rect = ((200, 120), (600, 380))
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
