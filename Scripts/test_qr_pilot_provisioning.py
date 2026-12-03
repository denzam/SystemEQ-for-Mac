#!/usr/bin/env python3
"""Focused checks for the QR pilot operator provisioning helper."""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent
MODULE_PATH = ROOT / "qr_pilot_create_session.py"
SPEC = importlib.util.spec_from_file_location("qr_pilot_create_session", MODULE_PATH)
assert SPEC and SPEC.loader
qr = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = qr
SPEC.loader.exec_module(qr)


def valid_response(expires_ms: int) -> dict:
    return {
        "sessionId": "s" * 22,
        "capabilities": {"mac": "m" * 43, "phone": "p" * 43},
        "expiresAt": expires_ms,
    }


def check_response_validation() -> None:
    now = 1_700_000_000_000
    capped = qr.validate_session_response(valid_response(now + 600_000), now, 120, 48000)
    assert capped["expiresAt"] == datetime.fromtimestamp((now + 120_000) / 1000, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    shorter = qr.validate_session_response(valid_response(now + 60_000), now, 120, 44100)
    assert shorter["sampleRate"] == 44100
    assert shorter["expiresAt"] == datetime.fromtimestamp((now + 60_000) / 1000, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    for bad in [
        valid_response(now - 1),
        {**valid_response(now + 60_000), "sessionId": "short"},
        {**valid_response(now + 60_000), "capabilities": {"mac": "m" * 43, "phone": "m" * 43}},
        {**valid_response(now + 60_000), "expiresAt": True},
        {**valid_response(now + 60_000), "capabilities": "no"},
    ]:
        try:
            qr.validate_session_response(bad, now, 120, 48000)
        except RuntimeError:
            pass
        else:
            raise AssertionError(f"accepted invalid response: {bad!r}")


def check_origin() -> None:
    assert qr.canonical_origin("https://PILOT.example.test/")[0] == "https://pilot.example.test"
    assert qr.canonical_origin("https://pilot.example.test:443")[0] == "https://pilot.example.test"
    assert qr.canonical_origin("https://pilot.example.test:444")[0] == "https://pilot.example.test:444"
    for bad in [
        "http://pilot.example.test",
        "https://pilot.example.test/path",
        "https://user:pass@pilot.example.test",
        "https://pilot.example.test?x=1",
        "https://pilot.example.test#x",
    ]:
        try:
            qr.canonical_origin(bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"accepted invalid origin: {bad}")


def check_write() -> None:
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        output = root / "session.json"
        qr.write_private_file(output, b"first\n")
        assert output.read_bytes() == b"first\n"
        assert stat.S_IMODE(output.stat().st_mode) == 0o600
        try:
            qr.write_private_file(output, b"second\n")
        except FileExistsError:
            pass
        else:
            raise AssertionError("overwrote an existing provisioning file")
        assert output.read_bytes() == b"first\n"
        assert not list(root.glob(".*.tmp-*"))

        directory = root / "directory"
        directory.mkdir()
        try:
            qr.write_private_file(directory, b"x")
        except FileExistsError:
            pass
        else:
            raise AssertionError("accepted a directory output")

        target = root / "target.json"
        target.write_bytes(b"target\n")
        symlink = root / "link.json"
        symlink.symlink_to(target)
        try:
            qr.write_private_file(symlink, b"x")
        except FileExistsError:
            pass
        else:
            raise AssertionError("accepted a symlink output")
        assert target.read_bytes() == b"target\n"

        parent_link = root / "parent-link"
        parent_link.symlink_to(root)
        try:
            qr.write_private_file(parent_link / "new.json", b"x")
        except ValueError:
            pass
        else:
            raise AssertionError("accepted a symlink parent")


def check_umask() -> None:
    with tempfile.TemporaryDirectory() as temp:
        output = Path(temp) / "umask.json"
        code = f"""
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location('qr', {str(MODULE_PATH)!r})
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
import os
os.umask(0o777)
module.write_private_file(pathlib.Path({str(output)!r}), b'x')
"""
        subprocess.run([sys.executable, "-c", code], check=True)
        assert stat.S_IMODE(output.stat().st_mode) == 0o600


def check_concurrency() -> None:
    with tempfile.TemporaryDirectory() as temp:
        output = Path(temp) / "session.json"
        code = f"""
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location('qr', {str(MODULE_PATH)!r})
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
try:
    module.write_private_file(pathlib.Path(sys.argv[1]), sys.argv[2].encode())
except FileExistsError:
    sys.exit(3)
"""
        processes = [
            subprocess.Popen([sys.executable, "-c", code, str(output), f"payload-{index}\n"])
            for index in range(8)
        ]
        codes = [process.wait() for process in processes]
        assert codes.count(0) == 1, codes
        assert codes.count(3) == 7, codes
        assert stat.S_IMODE(output.stat().st_mode) == 0o600
        assert output.read_text().startswith("payload-")
        assert not list(Path(temp).glob(".*.tmp-*"))


class FakeResponse:
    def __init__(self, status: int, body: bytes, headers: dict[str, str] | None = None):
        self.status = status
        self.body = body
        self.headers = headers or {}

    def read(self, amount: int = -1) -> bytes:
        return self.body[:amount] if amount >= 0 else self.body

    def getheader(self, name: str) -> str | None:
        return self.headers.get(name.lower())


class FakeConnection:
    response: FakeResponse
    calls: list[dict] = []

    def __init__(self, host, port, context=None, timeout=None):
        self.host = host
        self.port = port

    def request(self, method, path, body=None, headers=None):
        FakeConnection.calls.append({"method": method, "path": path, "body": body, "headers": headers})

    def getresponse(self):
        return FakeConnection.response

    def close(self):
        pass


def check_http() -> None:
    original = qr.HTTPSConnection
    qr.HTTPSConnection = FakeConnection
    try:
        FakeConnection.calls = []
        FakeConnection.response = FakeResponse(
            201,
            json.dumps(valid_response(1_700_000_060_000)).encode(),
            {"content-length": "100"},
        )
        value = qr.request_json("https://pilot.example.test", "pilot.example.test", 443, {"pairingSessionId": "x" * 22}, "s" * 32)
        assert value["sessionId"] == "s" * 22
        assert FakeConnection.calls[0]["path"] == "/v1/sessions"
        assert FakeConnection.calls[0]["headers"]["Origin"] == "https://pilot.example.test"

        for response in [
            FakeResponse(500, b"{}"),
            FakeResponse(302, b""),
            FakeResponse(201, b"{}", {"content-length": str(qr.MAX_RESPONSE + 1)}),
            FakeResponse(201, b"{" + b"x" * qr.MAX_RESPONSE),
            FakeResponse(201, b"not-json"),
            FakeResponse(201, b"{}", {"content-length": "bad"}),
        ]:
            FakeConnection.response = response
            try:
                qr.request_json("https://pilot.example.test", "pilot.example.test", 443, {}, "s" * 32)
            except (RuntimeError, ValueError, json.JSONDecodeError):
                pass
            else:
                raise AssertionError(f"accepted bad response: {response.status}")

        FakeConnection.calls = []
        FakeConnection.response = FakeResponse(200, b"{}")
        assert qr.close_session("https://pilot.example.test", "pilot.example.test", 443, "s" * 22, "m" * 43) == 200
        call = FakeConnection.calls[0]
        assert call["method"] == "POST"
        assert call["path"] == f"/v1/sessions/{'s' * 22}/close"
        assert call["headers"]["Authorization"] == f"Bearer {'m' * 43}"
        assert call["headers"]["X-Pairing-Role"] == "mac"
    finally:
        qr.HTTPSConnection = original


def main() -> int:
    checks = [
        check_origin,
        check_response_validation,
        check_write,
        check_umask,
        check_concurrency,
        check_http,
    ]
    for check in checks:
        check()
        print(f"PASS {check.__name__}")
    print("PASS operator provisioning checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
