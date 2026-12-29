#!/usr/bin/env python3
"""Runs a Tuff build with a debug script against a test profile, timestamps every debug-log line.

    tuff.py <app> <profile-dir> <timeout-s> <script-file | -> [ENV=VALUE ...]

Prints each debug log line prefixed with milliseconds since the process was spawned.
The script should end with `quit`; the process is killed at the timeout otherwise.
"""
import os, subprocess, sys, time, signal

app, profile, timeout, script_arg = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
extra = dict(a.split("=", 1) for a in sys.argv[5:])
script = sys.stdin.read() if script_arg == "-" else open(script_arg).read()
log = os.path.join(profile, "..", "debug-%d.log" % os.getpid())
log = os.path.abspath(log)
if os.path.exists(log):
    os.remove(log)
os.makedirs(profile, exist_ok=True)
env = dict(os.environ)
env.update({"TUFF_DATA_DIR": profile, "TUFF_DEBUG_SCRIPT": script, "TUFF_DEBUG_LOG": log,
            "TUFF_DEBUG_SHOW": "1",  # timings count only for a window on screen
            "TUFF_NO_NATIVE_MESSAGING": "1", "TUFF_NO_EXTENSION_UPDATES": "1"})
env.update(extra)
binary = os.path.join(app, "Contents/MacOS/Tuff")
t0 = time.perf_counter()
proc = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
# SAMPLE=<path>[:seconds] profiles the launch with /usr/bin/sample (1 ms interval).
if "SAMPLE" in extra:
    # SAMPLE=<path>[:seconds[:delay]]
    parts = extra["SAMPLE"].split(":")
    path, secs, delay = parts[0], (parts[1] if len(parts) > 1 else "5"), float(parts[2]) if len(parts) > 2 else 0
    def start_sampler():
        time.sleep(delay)
        subprocess.Popen(["/usr/bin/sample", str(proc.pid), secs, "1", "-file", path, "-mayDie"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    import threading
    threading.Thread(target=start_sampler, daemon=True).start()
pos = 0
deadline = t0 + timeout
buf = b""
try:
    while True:
        done = proc.poll() is not None
        try:
            with open(log, "rb") as f:
                f.seek(pos)
                chunk = f.read()
        except FileNotFoundError:
            chunk = b""
        if chunk:
            now = (time.perf_counter() - t0) * 1000
            pos += len(chunk)
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                print("%8.0f  %s" % (now, line.decode("utf-8", "replace")), flush=True)
        if done:
            break
        if time.perf_counter() > deadline:
            print("TIMEOUT: killing", flush=True)
            proc.send_signal(signal.SIGTERM)
            time.sleep(1.5)
            if proc.poll() is None:
                proc.kill()
            break
        time.sleep(0.001)
finally:
    print("%8.0f  exit=%s" % ((time.perf_counter() - t0) * 1000, proc.poll()), flush=True)
    try:
        os.remove(log)
    except OSError:
        pass
