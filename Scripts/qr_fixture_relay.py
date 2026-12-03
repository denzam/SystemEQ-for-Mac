#!/usr/bin/env python3
"""Fixture-only HTTPS relay for the Stage 4B2A local QR page.

This is not a production relay. It stores opaque encrypted signaling envelopes
for one local test run, enforces the Stage 2 mailbox shape, and is reachable only
on 127.0.0.1 with the certificate supplied by the fixture runner. It never logs
envelope payloads or capabilities.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import secrets
import signal
import ssl
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

ENVELOPE_KEYS = {"v", "sessionId", "from", "to", "type", "seq", "exp", "id", "iv", "ct"}
ROLES = {"mac", "phone"}
OTHER = {"mac": "phone", "phone": "mac"}
TYPES = {"offer", "answer", "cancel"}
TOKEN = re.compile(r"^[A-Za-z0-9_-]+$")
MAX_BODY = 64 * 1024
MAX_ENVELOPE = 32 * 1024
SESSION_TTL_MS = 10 * 60 * 1000
ALLOWED_ORIGINS = {"https://systemeq-qr.invalid", "https://phone.test"}
STATIC_MIME = {
    ".html": "text/html; charset=utf-8",
    ".mjs": "text/javascript; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".json": "application/json; charset=utf-8",
}
STATIC_FILES = {
    "/phone/phone-page.mjs": "phone/phone-page.mjs",
    "/phone/phone-app.mjs": "phone/phone-app.mjs",
    "/phone/phone.css": "phone/phone.css",
    "/phone/capture-adapter.mjs": "phone/capture-adapter.mjs",
    "/phone/capture-lifecycle.mjs": "phone/capture-lifecycle.mjs",
    "/phone/capture-input-worklet.js": "phone/capture-input-worklet.js",
    "/phone/vendor/measurement-transfer.mjs": "phone/vendor/measurement-transfer.mjs",
    "/phone/vendor/secure-link.mjs": "phone/vendor/secure-link.mjs",
    "/phone/vendor/secure-pairing.mjs": "phone/vendor/secure-pairing.mjs",
}
FIXTURE_STATIC_DIR = Path(__file__).resolve().parent / "qr_fixture" / "phone-page"


def token(length: int) -> str:
    raw = secrets.token_bytes(length)
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")[: length]


def cert_pin(path: Path) -> str:
    pem = path.read_text(encoding="ascii")
    der = ssl.PEM_cert_to_DER_cert(pem)
    return hashlib.sha256(der).hexdigest()


class Session:
    def __init__(self) -> None:
        self.id = token(22)
        self.mac = token(43)
        self.phone = token(43)
        self.expires_at = int(time.time() * 1000) + SESSION_TTL_MS
        self.lock = threading.Lock()
        self.messages: dict[str, list[dict]] = {"mac": [], "phone": []}
        self.next_seq: dict[str, int] = {"mac": 1, "phone": 1}

    def capabilities(self) -> dict:
        return {"sessionId": self.id, "expiresAt": self.expires_at, "capabilities": {"mac": self.mac, "phone": self.phone}}

    def reset(self) -> None:
        with self.lock:
            self.messages = {"mac": [], "phone": []}
            self.next_seq = {"mac": 1, "phone": 1}


class State:
    def __init__(self, pilot: str) -> None:
        self.pilot = pilot
        self.sessions: dict[str, Session] = {}
        self.lock = threading.Lock()

    def create(self) -> Session:
        session = Session()
        with self.lock:
            self.sessions[session.id] = session
        return session

    def get(self, session_id: str) -> Session | None:
        with self.lock:
            return self.sessions.get(session_id)


def validate_envelope(session: Session, role: str, envelope: dict) -> str | None:
    if not isinstance(envelope, dict) or set(envelope.keys()) != ENVELOPE_KEYS:
        return "invalid-envelope"
    if envelope.get("v") != 1:
        return "invalid-version"
    pairing_session = envelope.get("sessionId")
    if not isinstance(pairing_session, str) or len(pairing_session) != 22 or not TOKEN.fullmatch(pairing_session):
        return "invalid-session"
    if envelope.get("from") != role or envelope.get("to") != OTHER[role]:
        return "invalid-route"
    if envelope.get("type") not in TYPES:
        return "invalid-type"
    for key in ("seq", "exp"):
        value = envelope.get(key)
        if not isinstance(value, int) or isinstance(value, bool) or value <= 0:
            return "invalid-envelope"
    if envelope["seq"] > 8:
        return "sequence-limit"
    if envelope["exp"] <= int(time.time() * 1000):
        return "expired-envelope"
    for key in ("id", "iv"):
        value = envelope.get(key)
        if not isinstance(value, str) or not TOKEN.fullmatch(value):
            return "invalid-envelope"
    ciphertext = envelope.get("ct")
    if not isinstance(ciphertext, str) or not TOKEN.fullmatch(ciphertext):
        return "invalid-envelope"
    if len(json.dumps(envelope)) > MAX_ENVELOPE:
        return "too-large"
    return None


class Handler(BaseHTTPRequestHandler):
    server_version = "SystemEQFixtureRelay/1"
    protocol_version = "HTTP/1.1"

    @property
    def state(self) -> State:
        return self.server.state  # type: ignore[attr-defined]

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write("relay %s\n" % (fmt % args))
        sys.stderr.flush()

    def origin_allowed(self) -> bool:
        origin = self.headers.get("Origin", "")
        if not origin or origin in ALLOWED_ORIGINS:
            return True
        port = self.server.server_address[1]  # type: ignore[attr-defined]
        return origin == f"https://127.0.0.1:{port}"

    def reject_origin(self) -> None:
        self.send_response(403)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def cors(self) -> None:
        origin = self.headers.get("Origin", "")
        self.send_header("Access-Control-Allow-Origin", origin or "null")
        self.send_header("Vary", "Origin")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type, X-Pairing-Role")
        self.send_header("Cache-Control", "no-store")

    def preflight(self) -> None:
        if not self.origin_allowed():
            self.reject_origin()
            return
        self.send_response(204)
        self.cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def json_response(self, status: int, body: dict) -> None:
        data = json.dumps(body, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.cors()
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def read_body(self) -> bytes | None:
        length = self.headers.get("Content-Length")
        try:
            size = int(length or "0")
        except ValueError:
            return None
        if size < 0 or size > MAX_BODY:
            return None
        return self.rfile.read(size)

    def authorized(self, session: Session) -> str | None:
        header = self.headers.get("Authorization", "")
        role = self.headers.get("X-Pairing-Role", "")
        if role not in ROLES:
            return None
        expected = "Bearer " + (session.mac if role == "mac" else session.phone)
        if not secrets.compare_digest(header, expected):
            return None
        return role

    def serve_static(
        self,
        relative: str,
        fixture_entry: bool,
        directory: Path | None = None,
    ) -> None:
        directory = directory or getattr(self.server, "static_dir", None)
        if directory is None:
            self.json_response(404, {"error": "not-found"})
            return
        target = (directory / relative).resolve()
        try:
            target.relative_to(directory.resolve())
        except ValueError:
            self.json_response(404, {"error": "not-found"})
            return
        if not target.is_file():
            self.json_response(404, {"error": "not-found"})
            return
        body = target.read_bytes()
        if fixture_entry:
            mode = getattr(self.server, "fixture_mode", "positive")
            body = body.replace(b"__FIXTURE_MODE__", mode.encode("ascii"))
        self.send_response(200)
        self.send_header("Content-Type", STATIC_MIME.get(target.suffix, "application/octet-stream"))
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if target.suffix == ".html":
            self.send_header(
                "Content-Security-Policy",
                "default-src 'none'; script-src 'self'; style-src 'self'; "
                "connect-src 'self'; worker-src 'self'; media-src 'none'; "
                "img-src 'none'; base-uri 'none'; form-action 'none'; "
                "frame-ancestors 'none'"
            )
        self.end_headers()
        self.wfile.write(body)

    def do_OPTIONS(self) -> None:
        self.preflight()

    def do_POST(self) -> None:
        if not self.origin_allowed():
            self.reject_origin()
            return
        parsed = urlsplit(self.path)
        if parsed.path == "/v1/sessions":
            if not secrets.compare_digest(self.headers.get("X-Pilot-Secret", ""), self.state.pilot):
                self.json_response(403, {"error": "forbidden"})
                return
            session = self.state.create()
            self.json_response(201, session.capabilities())
            return
        parts = parsed.path.strip("/").split("/")
        if len(parts) < 3 or parts[0] != "v1" or parts[1] != "sessions":
            self.json_response(404, {"error": "not-found"})
            return
        session = self.state.get(parts[2])
        if session is None:
            self.json_response(404, {"error": "unknown-session"})
            return
        if len(parts) == 4 and parts[3] == "reset":
            if not secrets.compare_digest(self.headers.get("X-Pilot-Secret", ""), self.state.pilot):
                self.json_response(403, {"error": "forbidden"})
                return
            session.reset()
            self.json_response(200, {"accepted": True})
            return
        role = self.authorized(session)
        if role is None:
            self.json_response(401, {"error": "unauthorized"})
            return
        if len(parts) != 4 or parts[3] != "messages":
            self.json_response(404, {"error": "not-found"})
            return
        body = self.read_body()
        if body is None:
            self.json_response(413, {"error": "too-large"})
            return
        try:
            envelope = json.loads(body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self.json_response(400, {"error": "invalid-json"})
            return
        error = validate_envelope(session, role, envelope)
        if error is not None:
            self.json_response(400, {"error": error})
            return
        with session.lock:
            expected = session.next_seq[role]
            if envelope["seq"] != expected:
                self.json_response(409, {"error": "out-of-order"})
                return
            session.next_seq[role] = expected + 1
            session.messages[OTHER[role]].append(envelope)
        self.json_response(200, {"accepted": True})

    def do_GET(self) -> None:
        if not self.origin_allowed():
            self.reject_origin()
            return
        parsed = urlsplit(self.path)
        mode = getattr(self.server, "fixture_mode", "production")
        fixture_mode = mode not in (None, "production")
        if parsed.path == "/stage3a/peer.html":
            if fixture_mode:
                self.serve_static("peer.html", fixture_entry=True, directory=FIXTURE_STATIC_DIR)
            else:
                self.serve_static("stage3a/peer.html", fixture_entry=False)
            return
        if parsed.path == "/phone/fixture/fixture-entry.mjs":
            if fixture_mode:
                self.serve_static("fixture-entry.mjs", fixture_entry=False, directory=FIXTURE_STATIC_DIR)
            else:
                self.json_response(404, {"error": "not-found"})
            return
        if parsed.path.startswith("/phone/fixture/"):
            self.json_response(404, {"error": "not-found"})
            return
        static_relative = STATIC_FILES.get(parsed.path)
        if static_relative is not None:
            self.serve_static(static_relative, fixture_entry=False)
            return
        if parsed.path == "/foreign":
            body = b"""<!doctype html><html><body><script>window.webkit.messageHandlers.systemeqQR.postMessage({type:"close"});</script></body></html>"""
            self.send_response(200)
            self.cors()
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if parsed.path == "/mini":
            body = b"""<!doctype html><html><body><script>
window.__ice = {state: "new", candidates: 0, rtc: typeof RTCPeerConnection, secure: isSecureContext, visibility: document.visibilityState};
const pc = new RTCPeerConnection({iceServers: []});
pc.createDataChannel("stage3b2");
pc.onicecandidate = event => { window.__ice.candidates += 1; if (event.candidate === null) window.__ice.state = "complete"; };
pc.onicegatheringstatechange = () => { window.__ice.state = pc.iceGatheringState; };
pc.createOffer().then(offer => { window.__ice.offer = true; return pc.setLocalDescription(offer); }).then(() => { window.__ice.local = true; window.__ice.gather = pc.iceGatheringState; }).catch(error => { window.__ice.error = String(error); });
</script></body></html>"""
            self.send_response(200)
            self.cors()
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        parts = parsed.path.strip("/").split("/")
        if len(parts) != 4 or parts[0] != "v1" or parts[1] != "sessions" or parts[3] != "messages":
            self.json_response(404, {"error": "not-found"})
            return
        session = self.state.get(parts[2])
        if session is None:
            self.json_response(404, {"error": "unknown-session"})
            return
        role = self.authorized(session)
        if role is None:
            self.json_response(401, {"error": "unauthorized"})
            return
        query = parse_qs(parsed.query)
        try:
            after = int(query.get("after", ["0"])[0])
        except ValueError:
            self.json_response(400, {"error": "invalid-position"})
            return
        if after < 0 or after > 8 * 4:
            self.json_response(400, {"error": "invalid-position"})
            return
        with session.lock:
            mailbox = list(session.messages[role])
        next_position = len(mailbox)
        messages = mailbox[after:]
        if len(messages) > 8:
            self.json_response(400, {"error": "mailbox-limit"})
            return
        self.json_response(200, {"messages": messages, "next": next_position})


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--cert", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--ready-file", type=Path, required=True)
    parser.add_argument("--pilot-secret", default=secrets.token_urlsafe(32))
    parser.add_argument("--static-dir", type=Path)
    parser.add_argument("--fixture-mode", default="positive")
    args = parser.parse_args()

    state = State(args.pilot_secret)
    session = state.create()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    server.state = state  # type: ignore[attr-defined]
    server.static_dir = args.static_dir  # type: ignore[attr-defined]
    server.fixture_mode = args.fixture_mode  # type: ignore[attr-defined]
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(certfile=str(args.cert), keyfile=str(args.key))
    server.socket = context.wrap_socket(server.socket, server_side=True)
    port = server.server_address[1]
    ready = {
        "origin": f"https://127.0.0.1:{port}",
        "pin": cert_pin(args.cert),
        "pilotSecret": args.pilot_secret,
        **session.capabilities(),
    }
    args.ready_file.parent.mkdir(parents=True, exist_ok=True)
    temporary = args.ready_file.with_suffix(args.ready_file.suffix + ".tmp")
    temporary.write_text(json.dumps(ready, indent=2) + "\n", encoding="utf-8")
    os.replace(temporary, args.ready_file)

    def stop(_signum, _frame) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        server.serve_forever(poll_interval=0.1)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
