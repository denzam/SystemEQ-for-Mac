#!/usr/bin/env python3
"""Create one explicit short-lived QR pilot session file.

This is an operator tool, not part of the app. The registration secret is read
only from QR_PILOT_REGISTRATION_SECRET and is never written to the output.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import secrets
import ssl
import stat
import sys
from datetime import datetime, timezone
from http.client import HTTPSConnection
from pathlib import Path
from urllib.parse import urlsplit

PHONE_PATH = "/stage3a/peer.html"
MAX_RESPONSE = 16 * 1024
DEFAULT_TTL = 120
DEFAULT_SAMPLE_RATE = 48000


def token(length: int) -> str:
    return base64.urlsafe_b64encode(secrets.token_bytes(length)).decode("ascii").rstrip("=")[:22]


def canonical_origin(value: str) -> tuple[str, str, int]:
    parts = urlsplit(value)
    if parts.scheme != "https" or not parts.hostname:
        raise ValueError("origin must be an exact https origin")
    if parts.username or parts.password or parts.path not in ("", "/") or parts.query or parts.fragment:
        raise ValueError("origin must not contain a path, credentials, query or fragment")
    host = parts.hostname.lower()
    port = parts.port or 443
    if port < 1 or port > 65535:
        raise ValueError("origin port is invalid")
    display_host = f"[{host}]" if ":" in host and not host.startswith("[") else host
    canonical = f"https://{display_host}" if port == 443 else f"https://{display_host}:{port}"
    return canonical, host, port


def _valid_token(value: object, length: int) -> bool:
    return isinstance(value, str) and len(value) == length and all(
        character.isascii() and (character.isalnum() or character in "-_")
        for character in value
    )


def request_json(origin: str, host: str, port: int, body: dict, secret: str) -> dict:
    connection = HTTPSConnection(
        host,
        port,
        context=ssl.create_default_context(),
        timeout=10,
    )
    try:
        connection.request(
            "POST",
            "/v1/sessions",
            body=json.dumps(body, separators=(",", ":")),
            headers={
                "Content-Type": "application/json",
                "X-Pilot-Secret": secret,
                "Origin": origin,
            },
        )
        response = connection.getresponse()
        if response.status != 201:
            response.read(MAX_RESPONSE + 1)
            raise RuntimeError(f"session creation returned {response.status}")
        declared = response.getheader("Content-Length")
        if declared is not None:
            try:
                length = int(declared)
            except ValueError as error:
                raise RuntimeError("session creation returned an invalid length") from error
            if length < 0 or length > MAX_RESPONSE:
                response.read(MAX_RESPONSE + 1)
                raise RuntimeError("session creation response is too large")
        data = response.read(MAX_RESPONSE + 1)
        if len(data) > MAX_RESPONSE:
            raise RuntimeError("session creation response is too large")
        value = json.loads(data.decode("utf-8"))
        if not isinstance(value, dict):
            raise RuntimeError("session creation returned invalid JSON")
        return value
    finally:
        connection.close()


def close_session(
    origin: str,
    host: str,
    port: int,
    session_id: str,
    mac_bearer: str,
    timeout: float = 5,
) -> int:
    connection = HTTPSConnection(
        host,
        port,
        context=ssl.create_default_context(),
        timeout=timeout,
    )
    try:
        connection.request(
            "POST",
            f"/v1/sessions/{session_id}/close",
            body=b"",
            headers={
                "Authorization": f"Bearer {mac_bearer}",
                "X-Pairing-Role": "mac",
                "Origin": origin,
                "Cache-Control": "no-store",
            },
        )
        response = connection.getresponse()
        response.read(MAX_RESPONSE + 1)
        return response.status
    finally:
        connection.close()


def validate_session_response(
    value: dict,
    now_ms: int,
    ttl: int,
    sample_rate: int,
) -> dict:
    session_id = value.get("sessionId")
    capabilities = value.get("capabilities")
    expires_ms = value.get("expiresAt")
    if not _valid_token(session_id, 22):
        raise RuntimeError("relay returned an invalid session id")
    if not isinstance(capabilities, dict):
        raise RuntimeError("relay returned invalid capabilities")
    mac = capabilities.get("mac")
    phone = capabilities.get("phone")
    if not _valid_token(mac, 43) or not _valid_token(phone, 43) or mac == phone:
        raise RuntimeError("relay returned invalid capabilities")
    if isinstance(expires_ms, bool) or not isinstance(expires_ms, int):
        raise RuntimeError("relay returned an invalid expiry")
    effective_ms = min(expires_ms, now_ms + ttl * 1000)
    if effective_ms <= now_ms:
        raise RuntimeError("relay returned an expired session")
    expires_at = datetime.fromtimestamp(effective_ms / 1000, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {
        "relaySessionId": session_id,
        "macBearer": mac,
        "phoneBearer": phone,
        "sampleRate": sample_rate,
        "expiresAt": expires_at,
        "networkScope": "pilot-lan",
        "relayCertificateSHA256": None,
    }


def _ensure_parent(output: Path) -> Path:
    parent = output.parent
    existed = parent.exists()
    if not existed:
        parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(parent, 0o700)
    status = os.lstat(parent)
    if not stat.S_ISDIR(status.st_mode):
        raise ValueError("output parent must be a real directory")
    return parent


def write_private_file(output: Path, data: bytes) -> None:
    parent = _ensure_parent(output)
    try:
        os.lstat(output)
    except FileNotFoundError:
        pass
    else:
        raise FileExistsError("output already exists")
    temporary = parent / f".{output.name}.tmp-{secrets.token_hex(8)}"
    descriptor = os.open(
        temporary,
        os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
        0o600,
    )
    try:
        os.fchmod(descriptor, 0o600)
        view = memoryview(data)
        while view:
            written = os.write(descriptor, view)
            if written <= 0:
                raise OSError("short write")
            view = view[written:]
        os.fsync(descriptor)
    except BaseException:
        os.close(descriptor)
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass
        raise
    else:
        os.close(descriptor)
    try:
        os.link(temporary, output, follow_symlinks=False)
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def ttl_value(value: str) -> int:
    number = int(value)
    if number < 30 or number > 600:
        raise argparse.ArgumentTypeError("ttl must be between 30 and 600 seconds")
    return number


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--origin", required=True)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--ttl", type=ttl_value, default=DEFAULT_TTL)
    parser.add_argument("--sample-rate", type=int, default=DEFAULT_SAMPLE_RATE, choices=(44100, 48000))
    args = parser.parse_args()

    secret = os.environ.get("QR_PILOT_REGISTRATION_SECRET", "")
    if len(secret) < 16:
        print("QR_PILOT_REGISTRATION_SECRET must be set by the operator", file=sys.stderr)
        return 2
    output = args.output.expanduser()
    created: dict | None = None
    identity: tuple[str, str, int] | None = None
    written = False
    try:
        origin, host, port = canonical_origin(args.origin)
        identity = (origin, host, port)
        _ensure_parent(output)
        try:
            os.lstat(output)
        except FileNotFoundError:
            pass
        else:
            raise FileExistsError("output already exists")
        pairing_session_id = token(16)
        response = request_json(origin, host, port, {"pairingSessionId": pairing_session_id}, secret)
        now_ms = int(datetime.now(tz=timezone.utc).timestamp() * 1000)
        created = validate_session_response(response, now_ms, args.ttl, args.sample_rate)
        payload = {
            "relayOrigin": origin,
            "relaySessionId": created["relaySessionId"],
            "macBearer": created["macBearer"],
            "phoneBearer": created["phoneBearer"],
            "phonePageURL": origin + PHONE_PATH,
            "sampleRate": created["sampleRate"],
            "expiresAt": created["expiresAt"],
            "networkScope": created["networkScope"],
            "relayCertificateSHA256": created["relayCertificateSHA256"],
        }
        data = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
        write_private_file(output, data)
        written = True
    except FileExistsError:
        if created is not None and identity is not None:
            try:
                close_session(identity[0], identity[1], identity[2], created["relaySessionId"], created["macBearer"])
            except Exception:  # noqa: BLE001 - best-effort cleanup of an unused session
                pass
        print("pilot session not created: output already exists", file=sys.stderr)
        return 1
    except Exception as error:  # noqa: BLE001 - operator tool must report the cause
        if created is not None and identity is not None and not written:
            try:
                close_session(identity[0], identity[1], identity[2], created["relaySessionId"], created["macBearer"])
            except Exception:  # noqa: BLE001 - best-effort cleanup of an unused session
                pass
        print(f"pilot session not created: {error}", file=sys.stderr)
        return 1
    print(f"pilot session ready: {output} expires {created['expiresAt']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
