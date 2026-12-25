#!/usr/bin/env python3
"""Writes scripts/dmg/DS_Store, the Finder layout release.sh copies into Yuri.dmg.

Only needed when the layout changes (pip install ds_store mac_alias, in a venv):
  python3 make-layout.py /Volumes/Yuri     with a DMG mounted that has .background/background.tiff
"""
import os
import sys

from ds_store import DSStore
from mac_alias import Alias

volume = sys.argv[1]
picture = os.path.join(volume, ".background", "background.tiff")
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "DS_Store")
if os.path.exists(out):
    os.remove(out)

with DSStore.open(out, "w+") as store:
    root = store["."]
    root["vSrn"] = ("long", 1)
    root["bwsp"] = {
        # 400 of content and the title bar.
        "WindowBounds": "{{200, 200}, {660, 432}}",
        "ShowToolbar": False, "ShowSidebar": False, "ShowStatusBar": False,
        "ShowPathbar": False, "ShowTabView": False, "ContainerShowSidebar": False,
        "SidebarWidth": 0, "PreviewPaneVisibility": False,
    }
    root["icvl"] = ("type", b"icnv")
    root["icvp"] = {
        "viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": 128.0, "textSize": 13.0,
        "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0, "labelOnBottom": True,
        "showIconPreview": True, "showItemInfo": False, "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        "backgroundType": 2, "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
        # No pBBk bookmark beside it: that one names this very volume, and the next DMG would
        # open without its picture.
        "backgroundImageAlias": Alias.for_file(picture).to_bytes(),
    }
    store["Yuri.app"]["Iloc"] = (170, 180)
    store["Applications"]["Iloc"] = (490, 180)
