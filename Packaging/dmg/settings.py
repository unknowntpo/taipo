# Item #188: dmgbuild settings for the drag-to-install window (scripts/make-installer-dmg.sh).
# dmgbuild writes .DS_Store headlessly (ds_store + mac_alias, image attached with --nobrowse),
# so building the DMG never opens a Finder window.
# Defines: app (path to Taipo.app), background (path to background.png; background@2x.png beside it).
import os.path

app = defines["app"]  # noqa: F821 (provided by dmgbuild)

# Uncompressed read-only image: dmgbuild 2.0 ignores compression_level, so
# scripts/make-installer-dmg.sh converts it to UDZO zlib level 9 with hdiutil. release-macos-dmg.sh
# signs the result afterwards.
format = "UDRO"
filesystem = "HFS+"
files = [app]
# A bare symlink. macOS 26.3 Finder was seen drawing it as an empty dashed box (Item #197, open).
# A Finder alias file with a custom icon was tried and dropped: IconServices draws an alias file as a
# generic document and ignores its custom icon, and the bookmark embeds the build Mac's volume name
# and UUID. NSWorkspace.setIcon must never be called on this symlink: it follows the link and writes
# into the real /Applications.
symlinks = {"Applications": "/Applications"}
# No hide_extensions: it writes FinderInfo onto Taipo.app, which breaks `codesign --verify --strict`.

# A fixed 600 x 400 point icon view, no toolbar, sidebar, path bar or status bar. The background
# arrow (scripts/make-dmg-background.swift) is drawn between these two icon centres.
background = defines["background"]  # noqa: F821
window_rect = ((200, 120), (600, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
include_icon_view_settings = True
include_list_view_settings = False
arrange_by = None
icon_size = 112
text_size = 13
label_pos = "bottom"
show_icon_preview = False
show_item_info = False
icon_locations = {
    os.path.basename(app): (160, 190),
    "Applications": (440, 190),
}
