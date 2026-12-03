import assert from "node:assert/strict";
import {execFile} from "node:child_process";
import {createHash, randomBytes} from "node:crypto";
import {readFile, writeFile} from "node:fs/promises";
import https from "node:https";
import net from "node:net";
import {createRequire} from "node:module";
import {join, resolve} from "node:path";
import {promisify} from "node:util";

const require = createRequire(import.meta.url);
const execute = promisify(execFile);
assert(process.env.SYSTEMEQ_FIXTURE_DIR && process.env.MINIFLARE_PATH && process.argv[2]);
const {Miniflare, convertV4MiniflareOptions} = require(process.env.MINIFLARE_PATH);
const build = resolve(process.argv[2]);
const relay = join(build, "relay");
const app = join(build, "SystemEQQRConnectionPilot");

function findPort() {
  return new Promise((resolvePort, reject) => {
    const server = net.createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const port = server.address().port;
      server.close(() => resolvePort(port));
    });
  });
}

const port = await findPort();
const origin = `https://127.0.0.1:${port}`;
const secret = randomBytes(24).toString("base64url");
const runtime = new Miniflare(convertV4MiniflareOptions({
  host: "127.0.0.1", port, https: true, cf: false,
  modules: ["worker.mjs", "relay-worker.mjs"].map(name => ({type: "ESModule", path: join(relay, name)})),
  modulesRoot: relay,
  compatibilityDate: "2026-11-04",
  assets: {
    directory: join(relay, "phone-site"), binding: "ASSETS", run_worker_first: ["/*"],
    routerConfig: {has_user_worker: true},
    assetConfig: {html_handling: "none", not_found_handling: "none"}
  },
  durableObjects: {SESSIONS: {className: "SessionDurableObject", useSQLite: true}},
  bindings: {ALLOWED_ORIGIN: origin, PILOT_REGISTRATION_SECRET: secret}
}));

function request(path, {method = "GET", headers = {}, body} = {}) {
  return new Promise((resolveResponse, reject) => {
    const req = https.request(origin + path, {method, headers, rejectUnauthorized: false}, response => {
      const pin = createHash("sha256").update(response.socket.getPeerCertificate().raw).digest("hex");
      const chunks = [];
      response.on("data", chunk => chunks.push(chunk));
      response.on("error", reject);
      response.on("end", () => resolveResponse({
        status: response.statusCode, headers: response.headers, pin,
        text: Buffer.concat(chunks).toString("utf8")
      }));
    });
    req.setTimeout(8000, () => req.destroy(new Error("loopback request timed out")));
    req.on("error", reject);
    req.end(body);
  });
}

const results = {};

try {
  await runtime.ready;
  const entry = await request("/stage3a/peer.html");
  assert.equal(entry.status, 200);
  assert.match(entry.headers["permissions-policy"], /microphone=\(\)/);
  assert.match(entry.headers["content-security-policy"], /frame-ancestors 'none'/);
  assert.equal((await request("/phone/fixture/peer.html")).status, 404);
  assert.equal((await request("/phone/phone-page.mjs")).status, 404);
  assert.doesNotMatch((await request("/phone/connection.mjs")).text, /getUserMedia|AudioWorklet|sendWav|requestStream/);
  results.phonePolicy = "pass";
  for (const [mode, flag] of [["connect", "--selftest"], ["expiry", "--selftest-expiry"], ["refuse", "--selftest-refuse"]]) {
    const provision = await request("/v1/sessions", {
      method: "POST",
      headers: {"Origin": origin, "X-Pilot-Secret": secret, "Content-Type": "application/json"},
      body: JSON.stringify({pairingSessionId: randomBytes(16).toString("base64url")})
    });
    assert.equal(provision.status, 201);
    const value = JSON.parse(provision.text);
    const path = resolve(`session-${mode}.json`);
    const report = resolve(`report-${mode}.json`);
    const configured = mode === "refuse" ? "https://127.0.0.1:1" : origin;
    const expires = mode === "expiry" ? Date.now() + 4000 : value.expiresAt;
    if (mode === "connect") {
      const sessionPath = `/v1/sessions/${value.sessionId}/messages`;
      const phoneHeaders = {
        Origin: origin, Authorization: `Bearer ${value.capabilities.phone}`,
        "X-Pairing-Role": "phone", "Content-Type": "application/json"
      };
      const fakeAnswer = {
        v: 1, sessionId: randomBytes(16).toString("base64url"), from: "phone", to: "mac",
        type: "answer", seq: 1, exp: Date.now() + 20000,
        id: randomBytes(16).toString("base64url"), iv: randomBytes(12).toString("base64url"),
        ct: randomBytes(24).toString("base64url")
      };
      const reply = await request(sessionPath, {
        method: "POST", headers: phoneHeaders, body: JSON.stringify(fakeAnswer)
      });
      assert.equal(reply.status, 403);
      assert.equal(JSON.parse(reply.text).error, "wrong-session");
      results.phoneCannotBindRelay = "pass";
    }
    await writeFile(path, JSON.stringify({
      relayOrigin: configured, phonePageURL: configured + "/stage3a/peer.html",
      relaySessionId: value.sessionId, macBearer: value.capabilities.mac, phoneBearer: value.capabilities.phone,
      expiresAt: new Date(expires).toISOString().replace(/\.\d{3}Z$/, "Z"),
      networkScope: "fixture-loopback", sampleRate: 48000, relayCertificateSHA256: entry.pin
    }), {mode: 0o600, flag: "wx"});
    await execute(app, [flag, "--config", path, "--approved-origin", origin, "--report", report], {timeout: 55000});
    const result = JSON.parse(await readFile(report, "utf8"));
    assert.equal(result.status, "pass", JSON.stringify(result));
    const query = {Origin: origin, Authorization: `Bearer ${value.capabilities.phone}`, "X-Pairing-Role": "phone"};
    const owner = {Origin: origin, Authorization: `Bearer ${value.capabilities.mac}`, "X-Pairing-Role": "mac"};
    if (mode === "connect") {
      assert.equal((await request(`/v1/sessions/${value.sessionId}/messages?after=0`, {headers: query})).status, 410);
    } else {
      await request(`/v1/sessions/${value.sessionId}/close`, {method: "POST", headers: owner});
    }
    results[mode] = result;
  }
  await writeFile("result.json", JSON.stringify(results, null, 2) + "\n");
  console.log("Connection, no media, owner close, reuse refusal, expiry and wrong origin passed.");
} finally {
  await runtime.dispose();
}
