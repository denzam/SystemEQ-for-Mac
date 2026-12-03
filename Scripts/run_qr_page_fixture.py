#!/usr/bin/env python3
"""Isolated Stage 5B production-composition QR fixture.

Builds the app (proving the bundled resource), runs the non-WebRTC WKWebView
guards under XCTest, then compiles a standalone fixture host from the same
coordinator, bridge, receiver and analyzer sources. The host composes the real
coordinator with fixture session/route dependencies and runs real WebRTC
measurements against a local pinned HTTPS relay and a synthetic WKWebView phone.
Intended for run_fixture.py.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "SystemEQ for Mac.xcodeproj"
SCHEME = "SystemEQ for Mac"
RESOURCE = ROOT / "SystemEQ for Mac" / "Resources" / "QRMacPage.html"
HOST_MAIN = ROOT / "Scripts" / "qr_fixture" / "main.swift"
HOST_SOURCES = [
    ROOT / "SystemEQ for Mac" / "Audio" / "PhoneMicRoomAnalyzer.swift",
    ROOT / "SystemEQ for Mac" / "Audio" / "QRMeasurementReceiver.swift",
    ROOT / "SystemEQ for Mac" / "Audio" / "QRWebKitBridge.swift",
    ROOT / "SystemEQ for Mac" / "Audio" / "QRCalibrationSessionCoordinator.swift",
    HOST_MAIN,
]
XCTEST_FILTERS = [
    "SystemEQ for MacTests/QRWebPageIntegrationTests/testCSPHashAllowsInlineScript",
    "SystemEQ for MacTests/QRWebPageIntegrationTests/testMissingBootstrapDoesNotStart",
    "SystemEQ for MacTests/QRWebPageIntegrationTests/testForbiddenNavigationClosesBridge",
    "SystemEQ for MacTests/QRWebPageIntegrationTests/testForeignOriginMessageIsRejected",
    "SystemEQ for MacTests/QRWebPageIntegrationTests/testIframeDoesNotReplaceMainFrame",
    "SystemEQ for MacTests/QRWebPageIntegrationTests/testCancelDuringStartClosesBridgeAndReceiver",
]


def run(command: list[str], *, env: dict[str, str] | None = None, cwd: Path = ROOT) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        cwd=str(cwd),
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_json(path: Path, value: dict) -> None:
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    temporary.replace(path)


def wait_for(path: Path, timeout: float) -> dict:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if path.exists():
            try:
                return json.loads(path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                pass
        time.sleep(0.05)
    raise RuntimeError(f"timed out waiting for {path}")


class Relay:
    def __init__(
        self,
        cert: Path,
        key: Path,
        work: Path,
        index: int,
        pilot: str,
        fixture_mode: str | None = None,
    ) -> None:
        self.ready_path = work / f"relay-ready-{index}.json"
        self.log_path = work / f"relay-{index}.log"
        self.log = self.log_path.open("w", encoding="utf-8")
        command = [
            sys.executable,
            str(ROOT / "Scripts" / "qr_fixture_relay.py"),
            "--cert", str(cert),
            "--key", str(key),
            "--ready-file", str(self.ready_path),
            f"--pilot-secret={pilot}",
        ]
        if fixture_mode is not None:
            command.extend([
                "--static-dir", str(ROOT / "Web" / "QRPhonePage"),
                "--fixture-mode", fixture_mode,
            ])
        self.process = subprocess.Popen(
            command,
            cwd=str(ROOT),
            stdout=self.log,
            stderr=subprocess.STDOUT,
            text=True,
        )
        self.ready = wait_for(self.ready_path, 10)

    def stop(self) -> None:
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
        self.log.close()


def host_environment(
    ready: dict,
    pilot: str,
    phone_html: Path,
    result_path: Path,
) -> dict[str, str]:
    environment = os.environ.copy()
    environment.update({
        "QR_FIXTURE_RELAY_ORIGIN": ready["origin"],
        "QR_FIXTURE_RELAY_PIN": ready["pin"],
        "QR_FIXTURE_SESSION_ID": ready["sessionId"],
        "QR_FIXTURE_MAC_BEARER": ready["capabilities"]["mac"],
        "QR_FIXTURE_PHONE_BEARER": ready["capabilities"]["phone"],
        "QR_FIXTURE_PILOT_SECRET": pilot,
        "QR_FIXTURE_PHONE_HTML": str(phone_html),
        "QR_FIXTURE_HOST_RESULT": str(result_path),
    })
    return environment


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--keep-derived-data", action="store_true")
    args = parser.parse_args()

    fixture_path = os.environ.get("SYSTEMEQ_FIXTURE_DIR")
    if not fixture_path:
        parser.error("SYSTEMEQ_FIXTURE_DIR is required; run through Scripts/run_fixture.py")
    fixture_dir = Path(fixture_path)
    if not fixture_dir.is_absolute() or fixture_dir.resolve() != Path.cwd():
        parser.error("SYSTEMEQ_FIXTURE_DIR must match the isolated working directory")
    tls_dir = fixture_dir / "tls"
    tls_dir.mkdir(exist_ok=True)
    cert = tls_dir / "cert.pem"
    key = tls_dir / "key.pem"
    build_log = fixture_dir / "build-for-testing.log"
    compile_log = fixture_dir / "host-compile.log"
    xcode_log = fixture_dir / "xcodebuild.log"
    result_path = fixture_dir / "result.json"
    result_bundle = fixture_dir / "result.xcresult"
    host_binary = fixture_dir / "qr-page-host"
    pilot = secrets.token_urlsafe(32)
    relays: list[Relay] = []
    result: dict = {
        "stage": "5B",
        "status": "fail",
        "xctest": {},
        "host": [],
        "evidence": [
            "build-for-testing.log",
            "host-compile.log",
            "xcodebuild.log",
            "result.json",
        ],
    }

    try:
        if not shutil.which("openssl"):
            raise RuntimeError("openssl is required for the local fixture certificate")
        generate = run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "1",
            "-keyout", str(key), "-out", str(cert),
            "-subj", "/CN=127.0.0.1",
            "-addext", "subjectAltName=IP:127.0.0.1",
            "-addext", "keyUsage=digitalSignature,keyEncipherment",
            "-addext", "extendedKeyUsage=serverAuth",
        ])
        if generate.returncode != 0:
            raise RuntimeError("openssl certificate generation failed")

        check = run([sys.executable, str(ROOT / "Scripts" / "build_qr_page.py"), "--check"])
        if check.returncode != 0:
            raise RuntimeError("checked-in QR page resource is stale:\n" + check.stdout)

        build = subprocess.run(
            [
                "xcodebuild", "build-for-testing",
                "-project", str(PROJECT),
                "-scheme", SCHEME,
                "-destination", "platform=macOS",
                "CODE_SIGNING_ALLOWED=NO",
            ],
            cwd=str(ROOT),
            text=True,
            stdout=build_log.open("w", encoding="utf-8"),
            stderr=subprocess.STDOUT,
            check=False,
        )
        if build.returncode != 0:
            raise RuntimeError(f"xcodebuild build-for-testing failed with exit {build.returncode}")

        settings = run([
            "xcodebuild", "-showBuildSettings",
            "-project", str(PROJECT),
            "-scheme", SCHEME,
            "-destination", "platform=macOS",
        ])
        if settings.returncode != 0:
            raise RuntimeError("xcodebuild -showBuildSettings failed")
        match = re.search(r"^\s*BUILT_PRODUCTS_DIR = (.+)$", settings.stdout, re.MULTILINE)
        if match is None:
            raise RuntimeError("BUILT_PRODUCTS_DIR not found")
        products = Path(match.group(1).strip())
        app = products / "SystemEQ for Mac.app"
        bundled = app / "Contents" / "Resources" / "QRMacPage.html"
        if not bundled.exists():
            raise RuntimeError(f"bundled QR page missing at {bundled}")
        source_hash = sha256(RESOURCE)
        bundled_hash = sha256(bundled)
        if source_hash != bundled_hash:
            raise RuntimeError("bundled QR page hash differs from the checked-in resource")
        result["resource"] = {
            "source_sha256": source_hash,
            "bundle_sha256": bundled_hash,
            "bundle_path": str(bundled.relative_to(app)),
        }
        host_page = fixture_dir / "QRMacPage.html"
        shutil.copyfile(bundled, host_page)

        sdk = run(["xcrun", "--show-sdk-path"]).stdout.strip()
        if not sdk:
            raise RuntimeError("xcrun --show-sdk-path failed")
        compile_result = subprocess.run(
            [
                "xcrun", "swiftc", "-swift-version", "5",
                "-sdk", sdk, "-target", "arm64-apple-macos14.0",
                "-framework", "AppKit", "-framework", "WebKit",
                "-framework", "CryptoKit", "-framework", "Security",
                *[str(path) for path in HOST_SOURCES],
                "-o", str(host_binary),
            ],
            cwd=str(ROOT),
            text=True,
            stdout=compile_log.open("w", encoding="utf-8"),
            stderr=subprocess.STDOUT,
            check=False,
        )
        if compile_result.returncode != 0:
            raise RuntimeError(f"fixture host compile failed with exit {compile_result.returncode}")
        result["host_sha256"] = sha256(host_binary)

        relay_one = Relay(cert, key, fixture_dir, 1, pilot)
        relays.append(relay_one)
        phone_one = fixture_dir / "phone-1.html"
        build_phone = run([
            sys.executable, str(ROOT / "Scripts" / "build_qr_page.py"),
            "--phone-fixture", str(phone_one),
            "--relay-origin", relay_one.ready["origin"],
        ])
        if build_phone.returncode != 0:
            raise RuntimeError("phone fixture build failed:\n" + build_phone.stdout)

        xctest_environment = host_environment(
            relay_one.ready, pilot, phone_one, fixture_dir / "unused-host-result.json"
        )
        candidates = sorted(
            {path for directory in (products, products.parent) for path in directory.glob("*.xctestrun")},
            key=lambda path: path.stat().st_mtime,
            reverse=True,
        )
        if not candidates:
            raise RuntimeError("no xctestrun produced by build-for-testing")
        xctestrun = candidates[0]
        with xctestrun.open("rb") as handle:
            plan = plistlib.load(handle)
        for configuration in plan.get("TestConfigurations", []):
            for target in configuration.get("TestTargets", []):
                variables = target.setdefault("EnvironmentVariables", {})
                variables.update(xctest_environment)
                target["EnvironmentVariables"] = variables
        with xctestrun.open("wb") as handle:
            plistlib.dump(plan, handle)

        command = [
            "xcodebuild", "test-without-building",
            "-xctestrun", str(xctestrun),
            "-destination", "platform=macOS",
            "-resultBundlePath", str(result_bundle),
        ]
        for filter_value in XCTEST_FILTERS:
            command.append("-only-testing:" + filter_value)
        with xcode_log.open("w", encoding="utf-8") as log:
            xcode_result = subprocess.run(
                command,
                cwd=str(ROOT),
                text=True,
                stdout=log,
                stderr=subprocess.STDOUT,
                check=False,
            )
        output = xcode_log.read_text(encoding="utf-8", errors="replace")
        if xcode_result.returncode != 0:
            raise RuntimeError(f"xcodebuild test-without-building failed with exit {xcode_result.returncode}")
        executed = re.search(
            r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures?",
            output,
        )
        if executed is None:
            raise RuntimeError("xcodebuild produced no test summary")
        tests_executed = int(executed.group(1))
        tests_skipped = int(executed.group(2) or 0)
        tests_failed = int(executed.group(3))
        if tests_executed < len(XCTEST_FILTERS) or tests_failed != 0 or tests_skipped != 0:
            raise RuntimeError(
                f"unexpected XCTest summary: {tests_executed} executed, "
                f"{tests_failed} failed, {tests_skipped} skipped"
            )
        if "** TEST SUCCEEDED **" not in output and "** TEST EXECUTE SUCCEEDED **" not in output:
            raise RuntimeError("xcodebuild did not report TEST SUCCEEDED")
        result["xctest"] = {
            "executed": tests_executed,
            "failures": tests_failed,
            "skipped": tests_skipped,
        }
        relay_one.stop()
        relays.remove(relay_one)

        host_scenarios = [
            ("measure-48000", ["--mode", "measure", "--rate", "48000"], None),
            ("measure-44100", ["--mode", "measure", "--rate", "44100"], None),
            ("repeat-48000", ["--mode", "repeat", "--rate", "48000"], None),
            ("repeat-expired", ["--mode", "repeat-expired", "--rate", "48000"], None),
            ("repeat-late-signal", ["--mode", "repeat-late-signal", "--rate", "48000"], None),
            ("repeat-stale-recording", ["--mode", "repeat-stale-recording", "--rate", "48000"], None),
            ("delayed-recording-start", ["--mode", "delayed-recording-start", "--rate", "48000"], None),
            ("missing-recording-start", ["--mode", "missing-recording-start", "--rate", "48000"], None),
            ("wrong-recording-start", ["--mode", "wrong-recording-start", "--rate", "48000"], None),
            ("duplicate-recording-start", ["--mode", "duplicate-recording-start", "--rate", "48000"], None),
            ("cancel-recording-start", ["--mode", "cancel-recording-start", "--rate", "48000"], None),
            ("transport-loss-recording-start", ["--mode", "transport-loss-recording-start", "--rate", "48000"], None),
            ("cancel-handshake", ["--mode", "cancel-handshake", "--rate", "48000"], None),
            ("consent-denied", ["--mode", "consent-denied", "--rate", "48000"], None),
            ("route-denied", ["--mode", "route-denied", "--rate", "48000"], None),
            ("transport-loss", ["--mode", "transport-loss", "--rate", "48000"], None),
            ("duplicate-phone-ready", ["--mode", "duplicate-phone-ready", "--rate", "48000"], None),
            ("extra-message", ["--mode", "extra-message", "--rate", "48000"], None),
            ("early-result", ["--mode", "early-result", "--rate", "48000"], None),
            ("phone-page-48000", ["--mode", "phone-page-48000", "--rate", "48000"], "positive"),
            ("phone-page-44100", ["--mode", "phone-page-44100", "--rate", "44100"], "positive"),
            ("phone-page-denied", ["--mode", "phone-page-denied", "--rate", "48000"], "deny"),
            ("phone-page-empty", ["--mode", "phone-page-empty", "--rate", "48000"], "empty"),
            ("phone-page-ended", ["--mode", "phone-page-ended", "--rate", "48000"], "ended"),
            ("phone-page-cancel", ["--mode", "phone-page-cancel", "--rate", "48000"], "cancel"),
            ("phone-page-rate", ["--mode", "phone-page-rate", "--rate", "44100"], "rate"),
            ("phone-page-production-entry", ["--mode", "phone-page-production-entry", "--rate", "48000"], "production"),
            ("phone-page-production-e2e", ["--mode", "phone-page-production-e2e", "--rate", "48000"], "production"),
            ("phone-page-production-e2e-44100", ["--mode", "phone-page-production-e2e", "--rate", "44100"], "production"),
            ("phone-page-connection-only", ["--mode", "phone-page-connection-only", "--rate", "48000"], "production"),
        ]
        for index, (name, arguments, fixture_mode) in enumerate(host_scenarios, start=2):
            relay = Relay(cert, key, fixture_dir, index, pilot, fixture_mode=fixture_mode)
            relays.append(relay)
            phone = fixture_dir / f"phone-{index}.html"
            build_phone = run([
                sys.executable, str(ROOT / "Scripts" / "build_qr_page.py"),
                "--phone-fixture", str(phone),
                "--relay-origin", relay.ready["origin"],
            ])
            if build_phone.returncode != 0:
                raise RuntimeError("phone fixture build failed:\n" + build_phone.stdout)
            host_result_path = fixture_dir / f"host-{name}.json"
            environment = host_environment(relay.ready, pilot, phone, host_result_path)
            host_log_path = fixture_dir / f"host-{name}.log"
            with host_log_path.open("w", encoding="utf-8") as log:
                host_result = subprocess.run(
                    [str(host_binary), *arguments],
                    cwd=str(fixture_dir),
                    env=environment,
                    text=True,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    timeout=120,
                    check=False,
                )
            if host_result.returncode != 0:
                raise RuntimeError(f"host scenario {name} exited {host_result.returncode}")
            scenario = json.loads(host_result_path.read_text(encoding="utf-8"))
            if scenario.get("status") != "pass":
                raise RuntimeError(f"host scenario {name} failed: {scenario}")
            result["host"].append({"name": name, **scenario})
            relay.stop()
            relays.remove(relay)

        if result["host"]:
            result["playbackJoin"] = result["host"][0].get("playbackJoin")
        result["status"] = "pass"
        write_json(result_path, result)
        print(f"PASS XCTest {tests_executed} + host {len(result['host'])}; resource sha256={source_hash}")
        return 0
    except Exception as error:  # noqa: BLE001 - fixture must report the failing cause
        result["error"] = str(error)
        write_json(result_path, result)
        print(f"FAIL {error}", file=sys.stderr)
        return 1
    finally:
        for relay in relays:
            relay.stop()


if __name__ == "__main__":
    raise SystemExit(main())
