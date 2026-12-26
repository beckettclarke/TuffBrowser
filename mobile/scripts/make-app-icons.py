#!/usr/bin/env python3
"""Draws the app icons to choose from in Settings → Appearance (mobile/AppIcons/*.icon): Tuff's mark on a colour,
plus the illustrated editions (AppIcon-*.icon/Assets/Artwork.png) and their thumbnails in IconPreviews.xcassets.
The names and colours are the ones `AppIcon` in mobile/Tuff/UI/AppIconSettings.swift uses; change both together."""
import json, pathlib, shutil, subprocess

ROOT = pathlib.Path(__file__).resolve().parents[2]
APP_ICONS = ROOT / "mobile/AppIcons"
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
EDITIONS = [
    "Winter",
    "Glacier",
    "Magma",
    "Meadow",
    "Autumn",
    "Bubble",
    "Synth",
    "Blueprint",
    "Kintsugi",
    "Forged",
    "LiquidChrome",
    "Pixel",
    "Plush",
]


def srgb(colour):
    return "srgb:" + ",".join(f"{int(colour[i:i + 2], 16) / 255:.5f}" for i in (1, 3, 5)) + ",1.00000"


for name, (top, bottom, mark) in ICONS.items():
    folder = APP_ICONS / f"AppIcon-{name}.icon"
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

# Illustrated editions keep their 1024×1024 Artwork.png in place; write their icon.json and compact UI previews.
previews = APP_ICONS / "IconPreviews.xcassets"
shutil.rmtree(previews, ignore_errors=True)
previews.mkdir(parents=True)
(previews / "Contents.json").write_text(json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2) + "\n")

for name in EDITIONS:
    folder = APP_ICONS / f"AppIcon-{name}.icon"
    artwork = folder / "Assets/Artwork.png"
    if not artwork.exists():
        raise FileNotFoundError(f"Missing edition artwork: {artwork}")
    (folder / "icon.json").write_text(json.dumps({
        "fill": {"solid": "srgb:0.00000,0.00000,0.00000,1.00000"},
        "groups": [{"layers": [{"glass": False, "image-name": "Artwork.png", "name": "Artwork",
                                "position": {"scale": 1, "translation-in-points": [0, 0]}}],
                    "shadow": {"kind": "none", "opacity": 0}, "specular": False, "translucency": {"enabled": False, "value": 0}}],
        "supported-platforms": {"squares": ["iOS"]},
    }, indent=2) + "\n")

    imageset = previews / f"AppIconPreview-{name}.imageset"
    imageset.mkdir(parents=True)
    subprocess.run(
        ["sips", "-s", "format", "jpeg", "-s", "formatOptions", "90", "-z", "276", "276",
         str(artwork), "--out", str(imageset / "preview.jpg")],
        check=True, stdout=subprocess.DEVNULL,
    )
    (imageset / "Contents.json").write_text(json.dumps({
        "images": [{"filename": "preview.jpg", "idiom": "universal"}],
        "info": {"author": "xcode", "version": 1},
    }, indent=2) + "\n")
