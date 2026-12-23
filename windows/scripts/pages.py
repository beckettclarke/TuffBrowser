#!/usr/bin/env python3
"""Copies Tuff's own pages (history, bookmarks, downloads) out of the Mac app's Swift files into Tuff.App/Pages, where the
Windows app loads them. Run it after changing one; `--check` only says whether the copies are current, which CI does."""
import pathlib, sys

root = pathlib.Path(__file__).resolve().parents[2]
mac = root / "desktop/TuffBrowser"
out = root / "windows/Tuff.App/Pages"
PAGES = {
    "history": (mac / "Web/InternalPages.swift", 'private static let template = #"""\n'),
    "bookmarks": (mac / "Web/BookmarksPage.swift", 'private static let template = #"""\n'),
    "downloads": (mac / "Downloads/DownloadsPageTemplate.swift", 'static let html = #"""\n'),
}


def page(file, opening):
    text = file.read_text(encoding="utf-8")
    body = text.split(opening, 1)[1]
    body, _ = body.split('"""#', 1)
    # Swift takes the closing quotes' indentation off every line.
    indent = body[body.rfind("\n") + 1:]
    lines = [l[len(indent):] if l.startswith(indent) else l for l in body.split("\n")[:-1]]
    return "\n".join(lines) + "\n"


stale = []
for name, (file, opening) in PAGES.items():
    target = out / f"{name}.html"
    html = page(file, opening)
    if target.exists() and target.read_text(encoding="utf-8") == html:
        continue
    stale.append(name)
    if "--check" not in sys.argv:
        out.mkdir(exist_ok=True)
        target.write_text(html, encoding="utf-8")
if stale and "--check" in sys.argv:
    sys.exit(f"Out of date: {', '.join(stale)}. Run windows/scripts/pages.py.")
print("Pages:", ", ".join(stale) or "all current")
