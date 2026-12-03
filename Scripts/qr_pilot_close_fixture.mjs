#!/usr/bin/env node
// Real local relay close fixture for QRCalibrationPilotSessionCloser.
// Uses cached Miniflare/workerd and a loopback HTTPS origin only.

import {createRequire} from "node:module";
import {execFile} from "node:child_process";
import {createHash, randomBytes, X509Certificate} from "node:crypto";
import {mkdir, mkdtemp, readFile, rm, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {resolve, join} from "node:path";
import {promisify} from "node:util";
import https from "node:https";
import net from "node:net";
import {fileURLToPath} from "node:url";

const run = promisify(execFile);
const root = resolve(fileURLToPath(new URL("../", import.meta.url)));
const web = resolve(root, "Web", "QRPhonePage");
const cached = process.env.MINIFLARE_PATH;
if (!cached) {
  console.error("MINIFLARE_PATH must point at a cached Miniflare installation");
  process.exit(2);
}
const require = createRequire(import.meta.url);
const {Miniflare, convertV4MiniflareOptions} = require(cached);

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

function certificatePin(port) {
  return new Promise((resolvePin, reject) => {
    const request = https.get({
      host: "127.0.0.1",
      port,
      path: "/stage3a/peer.html",
      rejectUnauthorized: false
    }, response => {
      const certificate = response.socket.getPeerCertificate();
      response.resume();
      if (!certificate || !certificate.raw) {
        reject(new Error("no peer certificate"));
        return;
      }
      resolvePin(createHash("sha256").update(certificate.raw).digest("hex"));
    });
    request.once("error", reject);
  });
}

const contract = `import Foundation
enum LogLevel { case warning, info }
enum LogCategory { case calibration }
func dlog(_ message: @autoclosure () -> String, level: LogLevel = .info, category: LogCategory = .calibration) {}
struct QRCalibrationSessionMaterial: Equatable, Sendable {
    let relayOrigin: URL
    let relaySessionId: String
    let macBearer: String
    let phoneBearer: String
    let phonePageURL: URL
    let sampleRate: Int
    let expiresAt: Date
    let networkScope: String
    let relayCertificateSHA256: String?
}
protocol QRCalibrationSessionSourcing: Sendable { func acquireSession() async throws -> QRCalibrationSessionMaterial }
protocol QRCalibrationSessionClosing: Sendable { func closeSession(_ material: QRCalibrationSessionMaterial) async }
@main struct Probe {
    static func main() async {
        let config = URL(fileURLWithPath: CommandLine.arguments[1])
        let approved = URL(string: CommandLine.arguments[2])!
        var result: [String: Any] = ["acquired": false, "fileExistsAfter": true]
        do {
            let material = try await QRCalibrationPilotSessionSource(configURL: config, approvedOrigin: approved).acquireSession()
            result["acquired"] = true
            result["pinPresent"] = material.relayCertificateSHA256 != nil
            result["pinLength"] = material.relayCertificateSHA256?.count ?? -1
            result["fileExistsAfterClaim"] = FileManager.default.fileExists(atPath: config.path)
            let outcome = await QRCalibrationPilotSessionCloser(approvedOrigin: approved).close(material)
            result["closeOutcome"] = outcome.logDescription
            result["closeFailure"] = outcome.isFailure
            result["fileExistsAfter"] = FileManager.default.fileExists(atPath: config.path)
            result["sessionId"] = material.relaySessionId
            result["status"] = outcome == .closed ? "pass" : "fail"
        } catch {
            result["error"] = String(describing: error)
            result["status"] = "fail"
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            try data.write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
        } catch {
            exit(3)
        }
        exit(0)
    }
}
`;

const port = await freePort();
const origin = `https://127.0.0.1:${port}`;
const secret = randomBytes(24).toString("base64url");
const pairingSessionId = randomBytes(16).toString("base64url");
const service = new Miniflare(convertV4MiniflareOptions({
  host: "127.0.0.1",
  port,
  https: true,
  cf: false,
  modules: [
    {type: "ESModule", path: resolve(root, "Pilot", "worker", "pilot-worker.mjs")},
    {type: "ESModule", path: resolve(root, "Pilot", "worker", "relay-worker.mjs")}
  ],
  modulesRoot: resolve(root, "Pilot", "worker"),
  compatibilityDate: "2026-11-04",
  durableObjects: {SESSIONS: {className: "SessionDurableObject", useSQLite: true}},
  durableObjectsPersist: false,
  assets: {directory: web, binding: "ASSETS", run_worker_first: ["/*"], routerConfig: {has_user_worker: true}, assetConfig: {html_handling: "none", not_found_handling: "none"}},
  bindings: {PILOT_REGISTRATION_SECRET: secret, ALLOWED_ORIGIN: origin}
}));

let report = {runtime: "cached Miniflare/workerd", origin, status: "fail"};
try {
  await service.ready;
  const page = await service.dispatchFetch(origin + "/stage3a/peer.html");
  if (page.status !== 200) throw new Error(`page status ${page.status}`);
  const pin = await certificatePin(port);
  const create = await service.dispatchFetch(origin + "/v1/sessions", {
    method: "POST",
    headers: {"Content-Type": "application/json", "X-Pilot-Secret": secret, Origin: origin},
    body: JSON.stringify({pairingSessionId})
  });
  if (create.status !== 201) throw new Error(`create status ${create.status}`);
  const created = await create.json();
  const work = await mkdtemp(join(tmpdir(), "systemeq-stage5b-close-"));
  const config = join(work, "qr-pilot-session.json");
  const resultPath = join(work, "result.json");
  const expiresAt = new Date(Date.now() + 120_000).toISOString().replace(/\.\d{3}Z$/, "Z");
  const session = {
    relayOrigin: origin,
    relaySessionId: created.sessionId,
    macBearer: created.capabilities.mac,
    phoneBearer: created.capabilities.phone,
    phonePageURL: origin + "/stage3a/peer.html",
    sampleRate: 48000,
    expiresAt,
    networkScope: "pilot-lan",
    relayCertificateSHA256: pin
  };
  await writeFile(config, JSON.stringify(session, null, 2) + "\n", {mode: 0o600});
  const source = resolve(root, "SystemEQ for Mac", "Features", "QRCalibrationPilotSession.swift");
  const contractPath = join(work, "contract.swift");
  await writeFile(contractPath, contract, "utf8");
  const binary = join(work, "probe");
  const sdk = await run("xcrun", ["--show-sdk-path"]);
  await run("xcrun", [
    "swiftc", "-swift-version", "5", "-sdk", sdk.stdout.trim(),
    "-target", "arm64-apple-macos14.0",
    "-framework", "Security", "-framework", "CryptoKit",
    source, contractPath, "-o", binary
  ]);
  const tlsDir = join(work, "tls");
  await mkdir(tlsDir);
  await run("openssl", [
    "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "1",
    "-keyout", join(tlsDir, "key.pem"), "-out", join(tlsDir, "cert.pem"),
    "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"
  ]);
  const stubKey = await readFile(join(tlsDir, "key.pem"));
  const stubCert = await readFile(join(tlsDir, "cert.pem"));
  const stubPin = createHash("sha256").update(new X509Certificate(stubCert).raw).digest("hex");
  let redirectRequests = 0;
  let timeoutRequests = 0;
  const redirectServer = https.createServer({key: stubKey, cert: stubCert}, (request, response) => {
    redirectRequests += 1;
    response.writeHead(302, {Location: `${origin}/v1/sessions/${"s".repeat(22)}/close`});
    response.end();
  });
  const timeoutServer = https.createServer({key: stubKey, cert: stubCert}, () => {
    timeoutRequests += 1;
  });
  const listen = server => new Promise((resolvePort, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => resolvePort(server.address().port));
  });
  const redirectPort = await listen(redirectServer);
  const timeoutPort = await listen(timeoutServer);
  const redirectOrigin = `https://127.0.0.1:${redirectPort}`;
  const timeoutOrigin = `https://127.0.0.1:${timeoutPort}`;
  async function stubSession(path, stubOrigin, stubResult) {
    const value = {
      relayOrigin: stubOrigin,
      relaySessionId: "s".repeat(22),
      macBearer: "m".repeat(43),
      phoneBearer: "p".repeat(43),
      phonePageURL: stubOrigin + "/stage3a/peer.html",
      sampleRate: 48000,
      expiresAt,
      networkScope: "pilot-lan",
      relayCertificateSHA256: stubPin
    };
    await writeFile(path, JSON.stringify(value, null, 2) + "\n", {mode: 0o600});
    await run(binary, [path, stubOrigin, stubResult]).catch(() => {});
    return JSON.parse(await readFile(stubResult, "utf8"));
  }
  const redirectResultPath = join(work, "redirect-result.json");
  const timeoutResultPath = join(work, "timeout-result.json");
  const redirectResult = await stubSession(join(work, "redirect.json"), redirectOrigin, redirectResultPath);
  const timeoutResult = await stubSession(join(work, "timeout.json"), timeoutOrigin, timeoutResultPath);
  redirectServer.close();
  timeoutServer.closeAllConnections?.();
  timeoutServer.close();
  const probe = await run(binary, [config, origin, resultPath]).catch(error => ({stdout: error.stdout || "", stderr: error.stderr || String(error)}));
  const result = JSON.parse(await readFile(resultPath, "utf8"));
  const macAuth = {Authorization: `Bearer ${created.capabilities.mac}`, "X-Pairing-Role": "mac", Origin: origin};
  const phoneAuth = {Authorization: `Bearer ${created.capabilities.phone}`, "X-Pairing-Role": "phone", Origin: origin};
  const afterClose = await service.dispatchFetch(`${origin}/v1/sessions/${created.sessionId}/messages?after=0`, {headers: phoneAuth});
  const secondClose = await service.dispatchFetch(`${origin}/v1/sessions/${created.sessionId}/close`, {method: "POST", headers: macAuth});
  const secondBody = await secondClose.json();
  report = {
    runtime: "cached Miniflare/workerd",
    origin,
    pinMatched: typeof pin === "string" && pin.length === 64,
    pinLength: typeof pin === "string" ? pin.length : -1,
    acquired: result.acquired === true,
    closeOutcome: result.closeOutcome,
    probeStderr: probe.stderr,
    fileExistsAfterClaim: result.fileExistsAfterClaim,
    fileExistsAfter: result.fileExistsAfter,
    sessionId: created.sessionId,
    afterCloseStatus: afterClose.status,
    secondCloseStatus: secondClose.status,
    secondCloseIdempotent: secondBody.idempotent === true,
    redirectOutcome: redirectResult.closeOutcome,
    redirectRequests,
    timeoutOutcome: timeoutResult.closeOutcome,
    timeoutRequests,
    status: result.status === "pass" &&
      afterClose.status === 410 && secondClose.status === 200 && secondBody.idempotent === true &&
      redirectResult.closeOutcome === "http-302" && redirectRequests === 1 &&
      timeoutResult.closeOutcome === "timed-out" && timeoutRequests === 1 ? "pass" : "fail"
  };
  await writeFile("result.json", JSON.stringify(report, null, 2) + "\n");
  await rm(work, {recursive: true, force: true});
} catch (error) {
  report.error = String(error);
  await writeFile("result.json", JSON.stringify(report, null, 2) + "\n");
  console.error(error);
  process.exitCode = 1;
} finally {
  await service.dispose();
}
console.log(JSON.stringify(report));
if (report.status !== "pass") process.exitCode = 1;
