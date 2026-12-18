#!/usr/bin/env python3
"""Keep an extension page open through two worker updates in the Debug app."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import zipfile

app = Path(__file__).resolve().parents[2] / "build/Build/Products/Debug/Tuff.app/Contents/MacOS/Tuff"
key = "tuff-update-fixture"
digest = hashlib.sha256(("key:" + key).encode()).hexdigest()[:32]
identity = digest.translate(str.maketrans("0123456789abcdef", "abcdefghijklmnop"))

with tempfile.TemporaryDirectory(prefix="tuff-update-") as folder:
    log = Path(folder) / "debug.log"
    commands = []
    for version in range(1, 4):
        package = Path(folder) / f"version-{version}.zip"
        manifest = dict(manifest_version=3, name="Update test", key=key, version=f"{version}.0",
                        description="Replies with the installed version.", background={"service_worker": "worker.js"})
        with zipfile.ZipFile(package, "w") as archive:
            archive.writestr("manifest.json", json.dumps(manifest))
            archive.writestr("page.html", f"<title>Version {version}</title>")
            archive.writestr("worker.js", "chrome.runtime.onMessage.addListener((msg, sender, reply) => "
                             f"{{ if (msg === 'version') reply({version}); }});")
        commands.append(f"installfile {package}")
        if version == 1:
            commands.extend(["wait 1", f"open chrome-extension://{identity}/page.html"])
        commands.extend([f"waitjs 20 document.title === 'Version {version}'",
                         'asyncjs return "worker " + await browser.runtime.sendMessage("version")'])
    commands.append("quit")
    env = dict(os.environ, TUFF_DATA_DIR=folder, TUFF_DEBUG_SCRIPT="\n".join(commands),
               TUFF_DEBUG_LOG=str(log), TUFF_NO_EXTENSION_UPDATES="1")
    try:
        subprocess.run([app], env=env, stderr=subprocess.DEVNULL, timeout=75, check=True)
    finally:
        output = log.read_text() if log.exists() else ""
        print(output)
    assert "timed out" not in output
    for version in range(1, 4):
        assert f"success(worker {version})" in output
