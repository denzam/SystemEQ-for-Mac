import assert from "node:assert/strict";
import {createRequire} from "node:module";
import {fileURLToPath, pathToFileURL} from "node:url";
import {resolve} from "node:path";
import {writeFile} from "node:fs/promises";
import net from "node:net";
import {randomBytes} from "node:crypto";

const root = resolve(fileURLToPath(new URL("./", import.meta.url)));
const web = resolve(root, "..", "..", "Web", "QRPhonePage");
const cached = process.env.MINIFLARE_PATH;
if (!cached) {
  console.error("MINIFLARE_PATH must point at a cached Miniflare installation");
  process.exit(2);
}
const out = process.argv[2] || resolve(root, "local-check-result.json");
const require = createRequire(import.meta.url);
const {Miniflare, convertV4MiniflareOptions} = require(cached);
const {createInvitation, SecurePairing} = await import(
  pathToFileURL(resolve(web, "phone", "vendor", "secure-pairing.mjs"))
);

function freePort() {
  return new Promise((resolvePort, reject) => {
    const server = net.createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const port = server.address().port;
      server.close(() => resolvePort(port));
    });
  });
}

const port = await freePort();
const origin = `https://127.0.0.1:${port}`;
const pilotSecret = randomBytes(24).toString("base64url");
const report = {
  runtime: "cached Miniflare/workerd",
  origin,
  static: {},
  relay: {},
  status: "fail"
};
const service = new Miniflare(convertV4MiniflareOptions({
  host: "127.0.0.1",
  port,
  https: true,
  cf: false,
  modules: [
    {type: "ESModule", path: resolve(root, "pilot-worker.mjs")},
    {type: "ESModule", path: resolve(root, "relay-worker.mjs")}
  ],
  modulesRoot: root,
  compatibilityDate: "2026-11-04",
  durableObjects: {
    SESSIONS: {className: "SessionDurableObject", useSQLite: true}
  },
  durableObjectsPersist: false,
  assets: {directory: web, binding: "ASSETS", run_worker_first: ["/*"], routerConfig: {has_user_worker: true}, assetConfig: {html_handling: "none", not_found_handling: "none"}},
  bindings: {
    PILOT_REGISTRATION_SECRET: pilotSecret,
    ALLOWED_ORIGIN: origin
  }
}));

const fetch = (path, options = {}) => service.dispatchFetch(origin + path, options);

try {
  await service.ready;

  const page = await fetch("/stage3a/peer.html");
  const pageText = await page.text();
  assert.equal(page.status, 200);
  assert.match(pageText, /phone-page\.mjs/);
  assert.equal(page.headers.get("Referrer-Policy"), "no-referrer");
  assert.equal(page.headers.get("Cache-Control"), "no-store");
  assert.match(page.headers.get("Content-Security-Policy") || "", /frame-ancestors 'none'/);
  report.static.page = {status: page.status, headers: true};

  const module = await fetch("/phone/phone-page.mjs");
  assert.equal(module.status, 200);
  assert.match(module.headers.get("Content-Type") || "", /javascript/);
  report.static.module = module.status;

  const fixture = await fetch("/phone/fixture/fixture-entry.mjs");
  assert.equal(fixture.status, 404);
  report.static.fixture = fixture.status;

  const invitation = await createInvitation();
  const create = await fetch("/v1/sessions", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "X-Pilot-Secret": pilotSecret,
      Origin: origin
    },
    body: JSON.stringify({pairingSessionId: invitation.sessionId})
  });
  assert.equal(create.status, 201);
  const created = await create.json();
  assert.equal(typeof created.sessionId, "string");
  assert.equal(created.sessionId.length, 22);

  const mac = await SecurePairing.fromQR({role: "mac", qrPayload: invitation.qrPayload});
  const phone = await SecurePairing.fromQR({role: "phone", qrPayload: invitation.qrPayload});
  const macAuth = {
    "X-Pairing-Role": "mac",
    Authorization: `Bearer ${created.capabilities.mac}`,
    Origin: origin
  };
  const phoneAuth = {
    "X-Pairing-Role": "phone",
    Authorization: `Bearer ${created.capabilities.phone}`,
    Origin: origin
  };
  const offer = await mac.sealOffer([
    "v=0",
    "o=- 1 2 IN IP4 127.0.0.1",
    "s=-",
    "t=0 0",
    "a=group:BUNDLE 0",
    "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
    "c=IN IP4 0.0.0.0",
    "a=ice-ufrag:fixture",
    "a=ice-pwd:0123456789abcdef0123456789abcdef",
    `a=fingerprint:sha-256 ${Array(32).fill("11").join(":")}`,
    "a=setup:actpass",
    "a=mid:0",
    "a=sctp-port:5000",
    "a=candidate:1 1 udp 2122260223 127.0.0.1 5000 typ host",
    "a=end-of-candidates",
    ""
  ].join("\r\n"));
  const sendOffer = await fetch(`/v1/sessions/${created.sessionId}/messages`, {
    method: "POST",
    headers: {...macAuth, "Content-Type": "application/json"},
    body: JSON.stringify(offer)
  });
  assert.equal(sendOffer.status, 201);
  const readOffer = await fetch(`/v1/sessions/${created.sessionId}/messages?after=0`, {
    headers: phoneAuth
  });
  assert.equal(readOffer.status, 200);
  const mailbox = await readOffer.json();
  assert.equal(mailbox.messages.length, 1);
  assert.equal((await phone.acceptOffer(mailbox.messages[0])).sdp.length > 0, true);
  report.relay = {create: create.status, send: sendOffer.status, read: readOffer.status};

  const close = await fetch(`/v1/sessions/${created.sessionId}/close`, {
    method: "POST",
    headers: macAuth
  });
  assert.equal(close.status, 200);
  const afterClose = await fetch(`/v1/sessions/${created.sessionId}/messages?after=0`, {
    headers: phoneAuth
  });
  assert.equal(afterClose.status, 410);
  report.relay.close = close.status;
  report.relay.afterClose = afterClose.status;
  report.status = "pass";
} finally {
  await service.dispose();
  await writeFile(out, JSON.stringify(report, null, 2) + "\n");
}

console.log(JSON.stringify(report));
assert.equal(report.status, "pass");
