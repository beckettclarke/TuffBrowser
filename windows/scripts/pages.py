#!/usr/bin/env python3
"""Copies Tuff's own pages (history, bookmarks, downloads) and the script behind the media card out of the Mac app's Swift files into Tuff.App/Pages, where the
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


SCRIPTS = {"media": (root / "shared/TuffKit/Web/MediaSessionHook.swift", 'private static let script = """\n'),
           "translate": (root / "shared/TuffKit/Web/PageTranslation.swift", 'private static let script = #"""\n'),
           "speech": (root / "desktop/TuffBrowser/Web/PageSpeech.swift", 'private static let script = #"""\n'),
           "webapp": (root / "desktop/TuffBrowser/WebApps/WebAppManifest.swift", 'static let script = """\n')}


def page(file, opening, closing='"""#'):
    text = file.read_text(encoding="utf-8")
    body = text.split(opening, 1)[1]
    body, _ = body.split(closing, 1)
    # Swift takes the closing quotes' indentation off every line.
    indent = body[body.rfind("\n") + 1:]
    lines = [l[len(indent):] if l.startswith(indent) else l for l in body.split("\n")[:-1]]
    return "\n".join(lines) + "\n"


stale = []
made = [(name, out / f"{name}.html", page(*source)) for name, source in PAGES.items()]
# In these, Swift puts in the property's name itself, and reads two backslashes as one.
def script(file, opening):
    return page(file, opening) if opening.endswith('#"""\n') else page(file, opening, '"""').replace("\\(key)", "{{key}}").replace("\\\\", "\\")
made += [(name, out / f"{name}.js", script(*source)) for name, source in SCRIPTS.items()]


# The one place it talks to WebKit.
def speech(text):
    webkit = """  var handlers = window.webkit && window.webkit.messageHandlers;
  var bridge = handlers && handlers.tuffSpeech;
"""
    if webkit not in text:
        sys.exit("PageSpeech.swift's script talks to Tuff in another way now: change windows/scripts/pages.py.")
    ours = """  var view = window.chrome && window.chrome.webview, send = view && view.postMessage && view.postMessage.bind(view);
  var bridge = send && { postMessage: function (message) { message.tuff = 'speech'; send(message); } };
"""
    return text.replace(webkit, ours).replace("\\#(key)", "{{key}}")


made = [(name, target, speech(text) if name == "speech" else text) for name, target, text in made]
for name, target, html in made:
    if target.exists() and target.read_text(encoding="utf-8") == html:
        continue
    stale.append(name)
    if "--check" not in sys.argv:
        out.mkdir(exist_ok=True)
        target.write_text(html, encoding="utf-8")
if stale and "--check" in sys.argv:
    sys.exit(f"Out of date: {', '.join(stale)}. Run windows/scripts/pages.py.")
print("Pages:", ", ".join(stale) or "all current")
