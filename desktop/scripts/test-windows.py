#!/usr/bin/env python3
"""Exercise window ownership, close and relaunch with the Debug app and a throwaway profile."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

scripts = Path(__file__).resolve().parent
with tempfile.TemporaryDirectory(prefix="tuff-windows-") as directory:
    def run(commands):
        result = subprocess.run(
            [scripts / "debug-run.sh", commands + "; wait 0.3; quit"],
            env=dict(os.environ, TUFF_DATA_DIR=directory, TUFF_NO_EXTENSION_UPDATES="1",
                     TUFF_DEBUG_LOG=str(Path(directory) / "debug.log")),
            check=True, capture_output=True, text=True, timeout=60,
        )
        print(result.stdout)
        return result.stdout

    log = run("open tuff://history; newprofile Work; setprofile 1; newwindow tuff://bookmarks; "
              "info; newwindow tuff://downloads; closewindow; wait 0.3; incognito about:blank; windows")
    assert "profile=Work" in log
    assert 'private=false visible=true tabs=["tuff://history"]' in log
    assert 'private=false visible=true tabs=["tuff://bookmarks"]' in log
    assert 'private=true visible=true tabs=["about:blank"]' in log
    saved = json.loads((Path(directory) / "session.json").read_text())
    assert len(saved["windows"]) == 1
    other = saved["windows"][0]
    assert saved["spaces"][0]["profile"] == other["spaces"][0]["profile"]
    assert saved["spaces"][0]["id"] != other["spaces"][0]["id"]
    assert "about:blank" not in json.dumps(saved)
    log = run("windows; delprofile 1; profiles")
    assert 'window 0 private=false visible=true tabs=["tuff://history"]' in log
    assert 'window 1 private=false visible=true tabs=["tuff://bookmarks"]' in log
    saved = json.loads((Path(directory) / "session.json").read_text())
    assert len(saved["profiles"]) == len(saved["windows"][0]["profiles"]) == 1
    assert saved["spaces"][0]["profile"] == saved["windows"][0]["spaces"][0]["profile"]
