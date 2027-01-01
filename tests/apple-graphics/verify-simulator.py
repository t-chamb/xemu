#!/usr/bin/env python3
"""Run the Frame Lab fallback and resolution checks on an idle simulator."""
import argparse
import json
import plistlib
import shutil
import subprocess
import tempfile
import time
import uuid
from pathlib import Path


def sim(*args, **kwargs):
    return subprocess.run(["xcrun", "simctl", *args], check=True, **kwargs)


def exercise(device, identifier, log):
    with log.open("w") as stream:
        proc = subprocess.Popen(
            ["xcrun", "simctl", "launch", "--console", device, identifier,
             "--verify-frames"], stdout=stream, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline and proc.poll() is None:
                text = log.read_text(errors="replace")
                if "VERIFY FAIL" in text or "VERIFY DONE" in text:
                    break
                time.sleep(0.5)
            text = log.read_text(errors="replace")
            lines = [line for line in text.splitlines() if line.startswith("VERIFY ")]
            print("\n".join(lines), flush=True)
            if len(lines) != 13 or lines[-1] != "VERIFY DONE":
                raise RuntimeError(f"Incomplete test. See {log}")
            for i, line in enumerate(lines[:-1]):
                mode = ("Off", "MetalFX", "VideoToolbox")[i % 3]
                scale = i // 3 + 1
                expected = (f"VERIFY PASS case={i} mode={mode} width={640 * scale} "
                            f"height={480 * scale} source=32 repeats=32 generated=0 ")
                if not line.startswith(expected) or not line.endswith(" texture=64x32"):
                    raise RuntimeError(line)
        finally:
            subprocess.run(["xcrun", "simctl", "terminate", device, identifier],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.terminate()
                proc.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("udid", help="UDID from xcrun simctl list devices available")
    args = parser.parse_args()
    base = Path(__file__).resolve().parent / "build"
    app = base / "Build/Products/Release-iphonesimulator/FrameLab.app"
    if not app.is_dir():
        parser.error("Run ./build.sh iphonesimulator first")
    devices = json.loads(sim("list", "devices", "available", "-j",
                             capture_output=True).stdout)["devices"]
    device = next((d for group in devices.values() for d in group
                   if d["udid"] == args.udid), None)
    if not device or device["state"] != "Shutdown":
        parser.error("Select a shutdown simulator")
    name = device["name"]
    print(f"Testing {name}", flush=True)
    log = base / f"verify-{args.udid}.log"
    with tempfile.TemporaryDirectory() as folder:
        copy = Path(folder) / app.name
        shutil.copytree(app, copy)
        info = copy / "Info.plist"
        metadata = plistlib.loads(info.read_bytes())
        identifier = "org.xemu.FrameLab.test" + uuid.uuid4().hex
        metadata["CFBundleIdentifier"] = identifier
        info.write_bytes(plistlib.dumps(metadata))
        sim("boot", args.udid)
        try:
            sim("bootstatus", args.udid, stdout=subprocess.DEVNULL, timeout=120)
            sim("install", args.udid, str(copy))
            try:
                exercise(args.udid, identifier, log)
            finally:
                sim("uninstall", args.udid, identifier)
        finally:
            sim("shutdown", args.udid)


if __name__ == "__main__":
    main()
