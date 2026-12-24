#!/usr/bin/env python3
"""Copies the scripts Tuff runs in pages out of the shared Swift files into Shield/, the extension that runs them on Windows, and
Stores/, for the extension stores' pages, which extensions can't touch.
Run it after changing one; `--check` only says whether the copies are current, which CI does."""
import pathlib, sys

root = pathlib.Path(__file__).resolve().parents[2]
shared = root / "shared/TuffKit"
STORES = shared / "Extensions/ExtensionStoreBridge.swift"
SCRIPTS = {
    "Shield/passwords": (shared / "Passwords/PasswordForms.swift", "script"),
    "Shield/forms": (shared / "Passwords/AutofillForms.swift", "script"),
    "Stores/chrome": (STORES, "script"),
    "Stores/edge-relay": (STORES, "edgeRelay"),
    "Stores/edge": (STORES, "edgeShim"),
}
stale = []
for name, (file, constant) in SCRIPTS.items():
    body = file.read_text(encoding="utf-8").split(f'static let {constant} = #"""\n', 1)[1].split('"""#', 1)[0]
    indent = body[body.rfind("\n") + 1:]
    script = "\n".join(l[len(indent):] if l.startswith(indent) else l for l in body.split("\n")[:-1]) + "\n"
    script = f"// From {file.relative_to(root).as_posix()}, by windows/scripts/shield.py. Change it there.\n" + script
    target = root / f"windows/{name}.js"
    if target.exists() and target.read_text(encoding="utf-8") == script:
        continue
    stale.append(name)
    if "--check" not in sys.argv:
        target.parent.mkdir(exist_ok=True)
        target.write_text(script, encoding="utf-8")
if stale and "--check" in sys.argv:
    sys.exit(f"Out of date: {', '.join(stale)}. Run windows/scripts/shield.py.")
print("Scripts:", ", ".join(stale) or "all current")
