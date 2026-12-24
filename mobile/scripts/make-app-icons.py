#!/usr/bin/env python3
"""Draws the app icons to choose from in Settings → Appearance (mobile/AppIcons/*.icon): Tuff's mark on a colour.
The colours are the ones `AppIcon` in mobile/Tuff/UI/AppIconSettings.swift draws them with; change both together."""
import json, pathlib, shutil

ROOT = pathlib.Path(__file__).resolve().parents[2]
MARK = (ROOT / "branding/TuffBrowser Logo.svg").read_text().split(' d="')[1].split('"')[0]
# name: the background's colours from top to bottom, the mark's
ICONS = {
    "Light": ("#FFFFFF", "#E4E4E8", "#17171A"),
    "Black": ("#000000", "#000000", "#FFFFFF"),
    "Blue": ("#3D8BFF", "#1246C8", "#FFFFFF"),
    "Teal": ("#2CC7B8", "#0A6E78", "#FFFFFF"),
    "Purple": ("#9A6BFF", "#4B1FB8", "#FFFFFF"),
    "Pink": ("#FF6FA5", "#C41E63", "#FFFFFF"),
    "Orange": ("#FFA03C", "#DD4A12", "#FFFFFF"),
    "Green": ("#4CCB6B", "#12733A", "#FFFFFF"),
}


def srgb(colour):
    return "srgb:" + ",".join(f"{int(colour[i:i + 2], 16) / 255:.5f}" for i in (1, 3, 5)) + ",1.00000"


for name, (top, bottom, mark) in ICONS.items():
    folder = ROOT / f"mobile/AppIcons/AppIcon-{name}.icon"
    shutil.rmtree(folder, ignore_errors=True)
    (folder / "Assets").mkdir(parents=True)
    # As big and where it is on the main icon.
    (folder / "Assets/Mark.svg").write_text(
        '<svg width="1024" height="1024" viewBox="0 0 1024 1024" fill="none" xmlns="http://www.w3.org/2000/svg">\n'
        f'<path transform="translate(188 235) scale(3.68)" d="{MARK}" fill="{mark}"/>\n</svg>\n')
    fill = {"solid": srgb(top)} if top == bottom else {"linear-gradient": [srgb(top), srgb(bottom)]}
    (folder / "icon.json").write_text(json.dumps({
        "fill": fill,
        "groups": [{"layers": [{"glass": False, "image-name": "Mark.svg", "name": "Mark"}],
                    "shadow": {"kind": "none", "opacity": 0}, "specular": False, "translucency": {"enabled": False, "value": 0}}],
        "supported-platforms": {"squares": ["iOS"]},
    }, indent=2) + "\n")
