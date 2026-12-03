#!/usr/bin/env python3
from __future__ import annotations

import argparse
import shutil
import subprocess
import tempfile
from pathlib import Path
from platform import machine

PILOT = Path(__file__).resolve().parent
ROOT = PILOT.parents[1]
SWIFT_FILES = [
    "SystemEQ for Mac/Audio/QRWebKitBridge.swift",
    "SystemEQ for Mac/Audio/QRMeasurementReceiver.swift",
    "SystemEQ for Mac/Audio/PhoneMicRoomAnalyzer.swift",
    "SystemEQ for Mac/Features/QRCalibrationPilotSession.swift",
]


def build(destination: Path) -> None:
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".qr-pilot-") as directory:
        temporary = Path(directory) / "bundle"
        temporary.mkdir()
        executable = temporary / "SystemEQQRConnectionPilot"
        sources = [ROOT / path for path in SWIFT_FILES]
        sources.extend(sorted((PILOT / "mac").glob("*.swift")))
        sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "5", "-sdk", sdk, "-target", f"{machine()}-apple-macos14.0",
            "-framework", "AppKit", "-framework", "WebKit", "-framework", "CryptoKit", "-framework", "Security",
            "-o", str(executable), *map(str, sources)
        ], check=True)
        shutil.copyfile(ROOT / "SystemEQ for Mac/Resources/QRMacPage.html", temporary / "QRMacPage.html")
        service = temporary / "relay"
        service.mkdir()
        shutil.copytree(PILOT / "phone-site", service / "phone-site")
        shutil.copyfile(PILOT / "worker.mjs", service / "worker.mjs")
        shutil.copyfile(PILOT / "wrangler.jsonc", service / "wrangler.jsonc")
        shutil.copyfile(ROOT / "Pilot/worker/relay-worker.mjs", service / "relay-worker.mjs")
        shutil.copyfile(ROOT / "Scripts/qr_pilot_create_session.py", temporary / "create-session.py")
        shutil.copyfile(PILOT / "START.txt", temporary / "START.txt")
        temporary.rename(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    build(args.destination.absolute())
