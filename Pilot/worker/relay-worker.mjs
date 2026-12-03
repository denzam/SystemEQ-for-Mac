export const RELAY_LIMITS = Object.freeze({
  sessionTtlMs: 10 * 60 * 1000,
  maxBodyBytes: 48 * 1024,
  maxEnvelopeBytes: 32 * 1024,
  maxMessagesPerRole: 8,
  maxQueryAfter: 1_000_000,
  maxSequence: 8,
  sessionIdBytes: 16,
  capabilityBytes: 32,
  messageIdBytes: 16,
  ivBytes: 12
});

export const DEPLOYMENT_CONTRACT = Object.freeze({
  pilotRegistration: "Requires env.PILOT_REGISTRATION_SECRET of at least 16 characters; missing or short configuration returns 503 and wrong credentials return 401.",
  rateLimit: "Not implemented in this local fixture. Before a live launch add per-IP and per-token fixed-window limits, a daily budget cap, and alerts; never embed a production secret in the application.",
  origin: "Browser requests require env.ALLOWED_ORIGIN to be an exact https origin. CORS never replaces bearer-capability authorization; native no-Origin requests still require a capability or the pilot secret.",
  qrDelivery: "The Mac caller must place the relay sessionId and the phone capability in the QR, keep the Mac capability local, and discard the QR after the first accepted answer. The Worker does not render or scan QR codes.",
  storage: "Session metadata and envelopes are memory-only inside the Durable Object. There is no disk, database, analytics, or payload logging.",
  memoryLoss: "A fresh Durable Object without session state returns 410 session-lost. Clients must obtain a new QR and session; an empty mailbox is never reported as success after loss.",
  expiredDelivery: "Queued envelopes are checked against their exp on every read. If any unread envelope has expired, the relay terminates the session and returns 410 message-expired; it never skips a sequence number or returns the expired envelope.",
  readPosition: "The after query is the caller's consumed position. Messages with seq <= after are treated as acknowledged and are not returned; an expired message beyond after terminates the session with 410 message-expired.",
  audio: "No command, PCM, or audio route exists. Media remains on the direct WebRTC DataChannel.",
  testTimeHook: "env.__testNow is honored only by the local Node fixture. Production deployments must leave it unset."
});

const ENVELOPE_KEYS = Object.freeze(["v", "sessionId", "from", "to", "type", "seq", "exp", "id", "iv", "ct"]);
const encoder = new TextEncoder();
const decoder = new TextDecoder();

class HttpError extends Error {
  constructor(status, code) {
    super(code);
    this.name = "HttpError";
    this.status = status;
    this.code = code;
  }
}

function fail(status, code) {
  throw new HttpError(status, code);
}

function isPlainObject(value) {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function base64urlEncode(bytes) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function randomToken(bytes) {
  const data = new Uint8Array(bytes);
  crypto.getRandomValues(data);
  return base64urlEncode(data);
}

function tokenLength(bytes) {
  return Math.ceil((bytes * 4) / 3);
}

function validToken(value, bytes) {
  return typeof value === "string" && value.length === tokenLength(bytes) && /^[A-Za-z0-9_-]+$/.test(value);
}

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest("SHA-256", encoder.encode(text));
  return Array.from(new Uint8Array(digest)).map(byte => byte.toString(16).padStart(2, "0")).join("");
}

function timingSafeEqual(left, right) {
  if (typeof left !== "string" || typeof right !== "string" || left.length !== right.length) return false;
  let difference = 0;
  for (let index = 0; index < left.length; index++) difference |= left.charCodeAt(index) ^ right.charCodeAt(index);
  return difference === 0;
}

function nowMs(env) {
  const hook = env ? env.__testNow : undefined;
  const value = typeof hook === "function" ? hook() : Date.now();
  if (!Number.isSafeInteger(value) || value < 0) fail(500, "invalid-clock");
  return value;
}

function configuredOrigin(env) {
  const raw = env ? env.ALLOWED_ORIGIN : undefined;
  if (typeof raw !== "string") return null;
  try {
    const url = new URL(raw);
    if (url.protocol !== "https:" || url.origin !== raw) return null;
    return url.origin;
  } catch {
    return null;
  }
}

function jsonResponse(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff"
    }
  });
}

function withCors(response, origin, allowed) {
  const headers = new Headers(response.headers);
  headers.set("Cache-Control", "no-store");
  headers.set("X-Content-Type-Options", "nosniff");
  if (origin !== null) {
    headers.set("Vary", "Origin");
    if (origin === allowed) {
      headers.set("Access-Control-Allow-Origin", allowed);
      headers.set("Access-Control-Allow-Methods", "GET, POST, OPTIONS");
      headers.set("Access-Control-Allow-Headers", "Authorization, Content-Type, X-Pairing-Role");
      headers.set("Access-Control-Max-Age", "600");
    }
  }
  return new Response(response.body, {status: response.status, headers});
}

async function readLimitedBody(request, limit) {
  const rawLength = request.headers.get("content-length");
  if (rawLength !== null) {
    if (!/^[0-9]+$/.test(rawLength)) fail(400, "invalid-length");
    const declared = Number(rawLength);
    if (!Number.isSafeInteger(declared) || declared < 0) fail(400, "invalid-length");
    if (declared > limit) fail(413, "too-large");
  }
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > limit) {
        try {
          await reader.cancel();
        } catch {
        }
        fail(413, "too-large");
      }
      chunks.push(value);
    }
  } finally {
    try {
      reader.releaseLock();
    } catch {
    }
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return decoder.decode(bytes);
}

async function parseJsonBody(request) {
  const contentType = request.headers.get("content-type") || "";
  if (!/^application\/json(?:;|$)/i.test(contentType)) fail(415, "unsupported-media-type");
  const text = await readLimitedBody(request, RELAY_LIMITS.maxBodyBytes);
  if (text.trim().length === 0) fail(400, "invalid-json");
  let value;
  try {
    value = JSON.parse(text);
  } catch {
    fail(400, "invalid-json");
  }
  if (!isPlainObject(value)) fail(400, "invalid-json");
  return value;
}

function peerRole(role) {
  return role === "mac" ? "phone" : "mac";
}

function allowedType(role, type) {
  if (role === "mac") return type === "offer" || type === "cancel";
  return type === "answer" || type === "cancel";
}

function sessionNamespace(env) {
  const namespace = env ? env.SESSIONS : undefined;
  if (!namespace || typeof namespace.idFromName !== "function" || typeof namespace.get !== "function") {
    fail(503, "sessions-unconfigured");
  }
  return namespace;
}

function pilotSecret(env) {
  const secret = env ? env.PILOT_REGISTRATION_SECRET : undefined;
  if (typeof secret !== "string" || secret.length < 16) fail(503, "pilot-unconfigured");
  return secret;
}

function validateEnvelope(envelope, session, role, now) {
  if (!isPlainObject(envelope)) fail(400, "invalid-envelope");
  const keys = Object.keys(envelope).sort();
  if (keys.length !== ENVELOPE_KEYS.length || keys.some((key, index) => key !== [...ENVELOPE_KEYS].sort()[index])) {
    fail(400, "invalid-envelope");
  }
  if (envelope.v !== 1) fail(400, "invalid-version");
  if (session.pairingSessionId === null) {
    if (role !== "mac" || envelope.type !== "offer" || envelope.seq !== 1 ||
        !validToken(envelope.sessionId, RELAY_LIMITS.sessionIdBytes)) fail(403, "wrong-session");
  } else if (envelope.sessionId !== session.pairingSessionId) {
    fail(403, "wrong-session");
  }
  if (envelope.from !== role) fail(403, "wrong-sender");
  if (envelope.to !== peerRole(role)) fail(403, "wrong-recipient");
  if (!allowedType(role, envelope.type)) fail(403, "wrong-type");
  if (!Number.isSafeInteger(envelope.seq) || envelope.seq < 1 || envelope.seq > RELAY_LIMITS.maxSequence) {
    fail(400, "invalid-sequence");
  }
  if (!Number.isSafeInteger(envelope.exp) || envelope.exp <= now) fail(410, "expired");
  if (envelope.exp > session.expiresAt) fail(400, "invalid-expiry");
  if (!validToken(envelope.id, RELAY_LIMITS.messageIdBytes)) fail(400, "invalid-id");
  if (!validToken(envelope.iv, RELAY_LIMITS.ivBytes)) fail(400, "invalid-iv");
  if (typeof envelope.ct !== "string" || envelope.ct.length < 22 || !/^[A-Za-z0-9_-]+$/.test(envelope.ct) || envelope.ct.length > RELAY_LIMITS.maxEnvelopeBytes) {
    fail(400, "invalid-ct");
  }
  const serialized = JSON.stringify(envelope);
  if (encoder.encode(serialized).length > RELAY_LIMITS.maxEnvelopeBytes) fail(413, "too-large");
  return serialized;
}

async function createSession(request, env) {
  const expected = pilotSecret(env);
  const provided = request.headers.get("X-Pilot-Secret") || "";
  if (!timingSafeEqual(provided, expected)) fail(401, "pilot-denied");
  const body = await parseJsonBody(request);
  const keys = Object.keys(body).sort();
  if (keys.length !== 1 || keys[0] !== "pairingSessionId" || !validToken(body.pairingSessionId, RELAY_LIMITS.sessionIdBytes)) {
    fail(400, "invalid-request");
  }
  const now = nowMs(env);
  const sessionId = randomToken(RELAY_LIMITS.sessionIdBytes);
  const capabilities = {
    mac: randomToken(RELAY_LIMITS.capabilityBytes),
    phone: randomToken(RELAY_LIMITS.capabilityBytes)
  };
  const hashes = {
    mac: await sha256Hex(capabilities.mac),
    phone: await sha256Hex(capabilities.phone)
  };
  const expiresAt = now + RELAY_LIMITS.sessionTtlMs;
  const namespace = sessionNamespace(env);
  const stub = namespace.get(namespace.idFromName(sessionId));
  const initResponse = await stub.fetch(new Request("https://relay.internal/init", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({
      sessionId,
      pairingSessionId: env.BIND_DIAGNOSTIC_OFFER === true ? null : body.pairingSessionId,
      expiresAt,
      capabilities: hashes
    })
  }));
  if (!initResponse.ok) fail(502, "session-init-failed");
  return jsonResponse(201, {sessionId, expiresAt, capabilities});
}

export class SessionDurableObject {
  constructor(state, env) {
    this.state = state;
    this.env = env;
    this.session = null;
    this.terminated = null;
    this.queue = Promise.resolve();
  }

  async fetch(request) {
    try {
      return await this.enqueue(() => this.handle(request));
    } catch (error) {
      const status = error instanceof HttpError ? error.status : 500;
      const code = error instanceof HttpError ? error.code : "internal";
      return jsonResponse(status, {error: code});
    }
  }

  enqueue(operation) {
    const run = this.queue.then(operation, operation);
    this.queue = run.then(() => undefined, () => undefined);
    return run;
  }

  async handle(request) {
    const url = new URL(request.url);
    if (url.pathname === "/init") return this.initialize(request);
    this.assertLive();
    const match = url.pathname.match(/^\/v1\/sessions\/([A-Za-z0-9_-]{22})(\/messages|\/close)$/);
    if (!match) fail(404, "not-found");
    if (match[1] !== this.session.sessionId) fail(401, "wrong-session");
    const role = await this.authenticate(request);
    this.assertLive();
    if (this.session.closed && match[2] !== "/close") fail(410, "session-closed");
    if (match[2] === "/close") return this.close(request, role);
    return this.messages(request, role);
  }

  assertLive() {
    if (this.session === null) {
      if (this.terminated === "expired") fail(410, "session-expired");
      if (this.terminated === "closed") fail(410, "session-closed");
      fail(410, "session-lost");
    }
    const now = nowMs(this.env);
    if (now >= this.session.expiresAt) {
      this.terminate("expired");
      fail(410, "session-expired");
    }
    return now;
  }

  assertUnreadLive(role, after, now) {
    const expired = this.session.messages[role].find(message => message.seq > after && message.exp <= now);
    if (expired) {
      this.terminate("expired");
      fail(410, "message-expired");
    }
  }

  async initialize(request) {
    if (request.method !== "POST") fail(405, "method");
    if (this.session !== null || this.terminated !== null) fail(409, "session-ended");
    const body = await parseJsonBody(request);
    const keys = Object.keys(body).sort();
    const expected = ["capabilities", "expiresAt", "pairingSessionId", "sessionId"];
    if (keys.length !== expected.length || keys.some((key, index) => key !== expected[index])) fail(400, "invalid-request");
    if (!validToken(body.sessionId, RELAY_LIMITS.sessionIdBytes)) fail(400, "invalid-session");
    if (!(this.env.BIND_DIAGNOSTIC_OFFER === true && body.pairingSessionId === null) &&
        !validToken(body.pairingSessionId, RELAY_LIMITS.sessionIdBytes)) fail(400, "invalid-session");
    if (!Number.isSafeInteger(body.expiresAt)) fail(400, "invalid-expiry");
    const now = nowMs(this.env);
    if (body.expiresAt <= now || body.expiresAt > now + RELAY_LIMITS.sessionTtlMs) fail(400, "invalid-expiry");
    if (!isPlainObject(body.capabilities)) fail(400, "invalid-capabilities");
    const capabilityKeys = Object.keys(body.capabilities).sort();
    if (capabilityKeys.length !== 2 || capabilityKeys[0] !== "mac" || capabilityKeys[1] !== "phone") fail(400, "invalid-capabilities");
    for (const role of ["mac", "phone"]) {
      if (typeof body.capabilities[role] !== "string" || !/^[0-9a-f]{64}$/.test(body.capabilities[role])) {
        fail(400, "invalid-capabilities");
      }
    }
    this.session = {
      sessionId: body.sessionId,
      pairingSessionId: body.pairingSessionId,
      expiresAt: body.expiresAt,
      capabilities: {mac: body.capabilities.mac, phone: body.capabilities.phone},
      messages: {mac: [], phone: []},
      lastSeq: {mac: 0, phone: 0},
      seen: {mac: new Map(), phone: new Map()},
      closed: false
    };
    return jsonResponse(201, {initialized: true});
  }

  async authenticate(request) {
    const role = request.headers.get("X-Pairing-Role");
    if (role !== "mac" && role !== "phone") fail(401, "unauthorized");
    const authorization = request.headers.get("Authorization");
    const bearer = authorization ? authorization.match(/^Bearer\s+(.+)$/i) : null;
    if (!bearer) fail(401, "unauthorized");
    const token = bearer[1];
    if (!validToken(token, RELAY_LIMITS.capabilityBytes)) fail(401, "unauthorized");
    const hash = await sha256Hex(token);
    if (!timingSafeEqual(hash, this.session.capabilities[role])) fail(401, "unauthorized");
    return role;
  }

  messages(request, role) {
    if (request.method === "GET") return this.read(request, role);
    if (request.method === "POST") return this.send(request, role);
    fail(405, "method");
  }

  read(request, role) {
    const url = new URL(request.url);
    const raw = url.searchParams.get("after");
    if (raw !== null && !/^[0-9]+$/.test(raw)) fail(400, "invalid-after");
    const after = raw === null ? 0 : Number(raw);
    if (!Number.isSafeInteger(after) || after < 0 || after > RELAY_LIMITS.maxQueryAfter) fail(400, "invalid-after");
    const now = this.assertLive();
    this.assertUnreadLive(role, after, now);
    const queue = this.session.messages[role];
    const messages = queue.filter(message => message.seq > after);
    const next = queue.reduce((highest, message) => Math.max(highest, message.seq), after);
    return jsonResponse(200, {messages, next});
  }

  async send(request, role) {
    const body = await parseJsonBody(request);
    let now = this.assertLive();
    const serialized = validateEnvelope(body, this.session, role, now);
    const hash = await sha256Hex(serialized);
    now = this.assertLive();
    if (body.exp <= now) fail(410, "expired");
    const seen = this.session.seen[role];
    if (seen.has(body.id)) {
      if (seen.get(body.id) === hash) return jsonResponse(200, {accepted: true, duplicate: true, seq: body.seq});
      fail(409, "id-conflict");
    }
    if (body.seq !== this.session.lastSeq[role] + 1) fail(409, "out-of-order");
    if (this.session.messages[body.to].length >= RELAY_LIMITS.maxMessagesPerRole) fail(429, "mailbox-full");
    this.session.pairingSessionId ??= body.sessionId;
    this.session.messages[body.to].push(body);
    this.session.lastSeq[role] = body.seq;
    seen.set(body.id, hash);
    return jsonResponse(201, {accepted: true, duplicate: false, seq: body.seq});
  }

  async close(request, role) {
    if (request.method !== "POST") fail(405, "method");
    if (role !== "mac") fail(403, "owner-only");
    const body = await readLimitedBody(request, RELAY_LIMITS.maxBodyBytes);
    this.assertLive();
    if (body.trim().length !== 0) fail(400, "unexpected-body");
    if (this.session.closed) return jsonResponse(200, {closed: true, idempotent: true});
    this.session.closed = true;
    this.session.messages.mac.length = 0;
    this.session.messages.phone.length = 0;
    return jsonResponse(200, {closed: true, idempotent: false});
  }

  terminate(reason) {
    if (this.session) {
      this.session.messages.mac.length = 0;
      this.session.messages.phone.length = 0;
    }
    this.session = null;
    this.terminated = reason;
  }
}

export default {
  async fetch(request, env) {
    let origin = null;
    let allowed = null;
    try {
      origin = request.headers.get("Origin");
      if (origin !== null) {
        allowed = configuredOrigin(env);
        if (allowed === null || origin !== allowed) fail(403, "origin-denied");
      }
      if (request.method === "OPTIONS") {
        if (origin === null) fail(403, "origin-required");
        return withCors(new Response(null, {status: 204, headers: new Headers()}), origin, allowed);
      }
      const url = new URL(request.url);
      if (url.pathname === "/v1/sessions") {
        if (request.method !== "POST") fail(405, "method");
        return withCors(await createSession(request, env), origin, allowed);
      }
      const match = url.pathname.match(/^\/v1\/sessions\/([A-Za-z0-9_-]{22})(\/messages|\/close)$/);
      if (!match) fail(404, "not-found");
      const namespace = sessionNamespace(env);
      const stub = namespace.get(namespace.idFromName(match[1]));
      return withCors(await stub.fetch(request), origin, allowed);
    } catch (error) {
      const status = error instanceof HttpError ? error.status : 500;
      const code = error instanceof HttpError ? error.code : "internal";
      return withCors(jsonResponse(status, {error: code}), origin, allowed);
    }
  }
};
