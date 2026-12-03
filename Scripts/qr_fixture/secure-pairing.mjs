export const PROTOCOL_VERSION = 1;

export const ROLES = Object.freeze({MAC: "mac", PHONE: "phone"});
export const MESSAGE_TYPES = Object.freeze({OFFER: "offer", ANSWER: "answer", CANCEL: "cancel"});

export const LIMITS = Object.freeze({
  secretBytes: 32,
  sessionIdBytes: 16,
  messageIdBytes: 16,
  ivBytes: 12,
  sessionTtlMs: 10 * 60 * 1000,
  messageTtlMs: 2 * 60 * 1000,
  maxEnvelopeBytes: 32 * 1024,
  maxSdpBytes: 12 * 1024,
  maxCandidates: 32,
  maxCandidateBytes: 512,
  maxCancelReasonBytes: 256,
  maxMessagesPerDirection: 8,
  maxSequence: 8,
  maxQrBytes: 1024
});

export const RELAY_CONTRACT = Object.freeze({
  protocolVersion: PROTOCOL_VERSION,
  role: "untrusted-relay",
  authority: "none",
  storesPayload: false,
  logsPayload: false,
  decryptsPayload: false,
  authorizesConnections: false,
  routesBy: ["sessionId", "to"],
  visibleFields: ["v", "sessionId", "from", "to", "type", "seq", "exp", "id", "iv", "ct"],
  maxEnvelopeBytes: LIMITS.maxEnvelopeBytes,
  maxMessagesPerDirection: LIMITS.maxMessagesPerDirection,
  sessionTtlMs: LIMITS.sessionTtlMs,
  messageTtlMs: LIMITS.messageTtlMs,
  enforcement: "The future Worker must enforce envelope size, session lifetime, recipient routing, monotonic sequence, and replay limits before forwarding; endpoints re-check every limit and authenticate ciphertext.",
  cancelDelivery: "Best-effort only; a cancel with a missing earlier sequence is rejected as out-of-order, and the relay must not promise cancel delivery.",
  note: "The relay cannot authorize, decrypt, substitute identities, or log payloads. Endpoints verify the QR-secret AEAD and bind both WebRTC DTLS SHA-256 fingerprints inside the authenticated description."
});

export const CALLER_CONTRACT = Object.freeze({
  implementedByModule: [
    "QR secret generation and session-id derivation",
    "directional HKDF-SHA-256 keys",
    "AES-256-GCM offer, answer, and cancel envelopes",
    "size, lifetime, order, replay, single-pair, and closed-state checks",
    "SDP, candidate, and DTLS fingerprint binding",
    "synchronous local close independent of relay and session TTL"
  ],
  callerResponsibilities: [
    "Use one SecurePairing instance per QR and discard the QR after the first accepted answer.",
    "Render qrPayload only on the Mac screen and keep it out of relay URLs and logs.",
    "Pass SDP with all ICE candidates and the DTLS SHA-256 fingerprint to sealOffer or sealAnswer.",
    "Apply only the SDP returned by acceptOffer or acceptAnswer to RTCPeerConnection.",
    "Keep endpoint clocks within the message TTL; envelopes use absolute epoch milliseconds.",
    "Call close() for guaranteed local shutdown; it is synchronous, needs no relay or valid session time, and wins over in-flight operations.",
    "Treat sealCancel as best-effort remote notification; it closes local state even if envelope creation fails, while close() remains the explicit guaranteed shutdown.",
    "Close RTCPeerConnection and call close() or sealCancel on timeout, user cancel, or mismatch.",
    "Treat the relay as untrusted and never accept its claim of authorization."
  ],
  remoteCancelDelivery: "Best-effort; a cancel whose earlier sequence was not received is rejected as out-of-order, so callers must close locally by their deadline and must not promise remote cancel delivery.",
  notImplemented: ["QR rendering", "QR scanning", "RTCPeerConnection setup", "relay transport", "Cloudflare Worker", "microphone capture", "persistent storage"],
  relay: RELAY_CONTRACT
});

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const cryptoImpl = globalThis.crypto;
if (!cryptoImpl || !cryptoImpl.subtle) throw new Error("Web Crypto is unavailable");

const PEER = Object.freeze({mac: "phone", phone: "mac"});
const DIRECTIONS = Object.freeze({
  "mac>phone": "SystemEQ-Pairing-v1|mac>phone",
  "phone>mac": "SystemEQ-Pairing-v1|phone>mac"
});
const SESSION_INFO = "SystemEQ-Pairing-v1/session-id";
const INVITATION_PREFIX = "seqpair1";
const ENVELOPE_KEYS = Object.freeze(["v", "sessionId", "from", "to", "type", "seq", "exp", "id", "iv", "ct"]);

export class PairingError extends Error {
  constructor(code, message = code) {
    super(message);
    this.name = "PairingError";
    this.code = code;
  }
}

function fail(code, message = code) {
  throw new PairingError(code, message);
}

function isRole(value) {
  return value === ROLES.MAC || value === ROLES.PHONE;
}

function isMessageType(value) {
  return value === MESSAGE_TYPES.OFFER || value === MESSAGE_TYPES.ANSWER || value === MESSAGE_TYPES.CANCEL;
}

function isPlainObject(value) {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function byteLength(text) {
  return encoder.encode(text).length;
}

function secureRandom(length) {
  const bytes = new Uint8Array(length);
  cryptoImpl.getRandomValues(bytes);
  return bytes;
}

function randomBytes(source, length) {
  if (typeof source !== "function") fail("invalid-random");
  let bytes;
  try {
    bytes = source(length);
  } catch {
    fail("invalid-random");
  }
  if (!(bytes instanceof Uint8Array) || bytes.length !== length) fail("invalid-random");
  return bytes;
}

function b64urlEncode(bytes) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function b64urlDecode(text, maxBytes = LIMITS.maxEnvelopeBytes) {
  if (typeof text !== "string" || !text || !/^[A-Za-z0-9_-]+$/.test(text) || text.length > maxBytes * 2) {
    fail("invalid-envelope");
  }
  const padded = text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4);
  let binary;
  try {
    binary = atob(padded);
  } catch {
    fail("invalid-envelope");
  }
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  if (bytes.length > maxBytes || b64urlEncode(bytes) !== text) fail("invalid-envelope");
  return bytes;
}

async function sha256(bytes) {
  return new Uint8Array(await cryptoImpl.subtle.digest("SHA-256", bytes));
}

function concatBytes(...chunks) {
  const total = chunks.reduce((sum, chunk) => sum + chunk.length, 0);
  const result = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.length;
  }
  return result;
}

function normalizeFingerprint(value) {
  if (typeof value !== "string") fail("invalid-description");
  const parts = value.split(":");
  if (parts.length !== 32 || !parts.every(part => /^[0-9A-Fa-f]{2}$/.test(part))) fail("invalid-description");
  return parts.map(part => part.toUpperCase()).join(":");
}

function extractFingerprint(sdp) {
  const matches = [...sdp.matchAll(/^a=fingerprint:sha-256 ([0-9A-Fa-f:]+)\r?$/gm)];
  if (matches.length === 0) fail("missing-fingerprint");
  const fingerprints = matches.map(match => normalizeFingerprint(match[1]));
  if (new Set(fingerprints).size !== 1) fail("invalid-description");
  return fingerprints[0];
}

function extractCandidates(sdp) {
  return sdp.split(/\r?\n/).filter(line => line.startsWith("a=candidate:")).map(line => line.slice(2).trim());
}

function descriptionFromSdp(sdp) {
  if (typeof sdp !== "string" || sdp.includes("\0")) fail("invalid-description");
  if (byteLength(sdp) > LIMITS.maxSdpBytes) fail("too-large");
  const fingerprint = extractFingerprint(sdp);
  const candidates = extractCandidates(sdp);
  if (candidates.length === 0) fail("missing-candidates");
  if (candidates.length > LIMITS.maxCandidates) fail("candidate-limit");
  for (const candidate of candidates) {
    if (!/^candidate:[^\r\n]+$/.test(candidate)) fail("invalid-description");
    if (byteLength(candidate) > LIMITS.maxCandidateBytes) fail("too-large");
  }
  return {sdp, candidates, fingerprint};
}

function validateDescriptionPayload(payload, role, sessionId) {
  if (!isPlainObject(payload)) fail("invalid-description");
  if (payload.role !== role) fail("wrong-role");
  if (payload.sessionId !== sessionId) fail("wrong-session");
  const description = descriptionFromSdp(payload.sdp);
  if (payload.fingerprint !== description.fingerprint) fail("fingerprint-mismatch");
  return description;
}

function encodeAad(envelope) {
  return encoder.encode(JSON.stringify([
    envelope.v,
    envelope.sessionId,
    envelope.from,
    envelope.to,
    envelope.type,
    envelope.seq,
    envelope.exp,
    envelope.id
  ]));
}

function validateEnvelope(envelope) {
  if (!isPlainObject(envelope)) fail("invalid-envelope");
  const keys = Object.keys(envelope).sort();
  if (keys.length !== ENVELOPE_KEYS.length || keys.some((key, index) => key !== [...ENVELOPE_KEYS].sort()[index])) {
    fail("invalid-envelope");
  }
  if (envelope.v !== PROTOCOL_VERSION) fail("invalid-version");
  if (typeof envelope.sessionId !== "string" || b64urlDecode(envelope.sessionId, LIMITS.sessionIdBytes).length !== LIMITS.sessionIdBytes) fail("invalid-envelope");
  if (!isRole(envelope.from) || !isRole(envelope.to) || envelope.from === envelope.to) fail("wrong-role");
  if (!isMessageType(envelope.type)) fail("invalid-envelope");
  if (!Number.isSafeInteger(envelope.seq) || envelope.seq < 1) fail("invalid-envelope");
  if (envelope.seq > LIMITS.maxSequence) fail("sequence-limit");
  if (!Number.isSafeInteger(envelope.exp) || envelope.exp <= 0) fail("invalid-envelope");
  if (typeof envelope.id !== "string" || b64urlDecode(envelope.id, LIMITS.messageIdBytes).length !== LIMITS.messageIdBytes) fail("invalid-envelope");
  if (typeof envelope.iv !== "string" || b64urlDecode(envelope.iv, LIMITS.ivBytes).length !== LIMITS.ivBytes) fail("invalid-envelope");
  if (typeof envelope.ct !== "string") fail("invalid-envelope");
  const ciphertext = b64urlDecode(envelope.ct, LIMITS.maxEnvelopeBytes);
  if (ciphertext.length < 16) fail("invalid-envelope");
  return envelope;
}

export function encodeEnvelope(envelope) {
  validateEnvelope(envelope);
  const text = JSON.stringify(envelope);
  if (byteLength(text) > LIMITS.maxEnvelopeBytes) fail("too-large");
  return text;
}

export function decodeEnvelope(text) {
  if (typeof text !== "string" || byteLength(text) > LIMITS.maxEnvelopeBytes) fail("too-large");
  let envelope;
  try {
    envelope = JSON.parse(text);
  } catch {
    fail("invalid-envelope");
  }
  return validateEnvelope(envelope);
}

function normalizeEnvelope(value) {
  if (typeof value === "string") return decodeEnvelope(value);
  return decodeEnvelope(encodeEnvelope(value));
}

async function deriveKeys(secretBytes, sessionIdBytes) {
  const material = await cryptoImpl.subtle.importKey("raw", secretBytes, "HKDF", false, ["deriveKey"]);
  const macToPhone = await cryptoImpl.subtle.deriveKey(
    {name: "HKDF", hash: "SHA-256", salt: sessionIdBytes, info: encoder.encode(DIRECTIONS["mac>phone"])},
    material,
    {name: "AES-GCM", length: 256},
    false,
    ["encrypt", "decrypt"]
  );
  const phoneToMac = await cryptoImpl.subtle.deriveKey(
    {name: "HKDF", hash: "SHA-256", salt: sessionIdBytes, info: encoder.encode(DIRECTIONS["phone>mac"])},
    material,
    {name: "AES-GCM", length: 256},
    false,
    ["encrypt", "decrypt"]
  );
  return {macToPhone, phoneToMac};
}

export async function createInvitation(options = {}) {
  const now = options.now ?? Date.now();
  const ttlMs = options.ttlMs ?? LIMITS.sessionTtlMs;
  const random = options.random === undefined ? secureRandom : options.random;
  if (!Number.isSafeInteger(now) || now < 0) fail("invalid-invitation");
  if (!Number.isSafeInteger(ttlMs) || ttlMs <= 0 || ttlMs > LIMITS.sessionTtlMs) fail("invalid-invitation");
  const secretBytes = randomBytes(random, LIMITS.secretBytes);
  const expiresAt = now + ttlMs;
  const qrPayload = `${INVITATION_PREFIX}.${b64urlEncode(secretBytes)}.${expiresAt}`;
  if (byteLength(qrPayload) > LIMITS.maxQrBytes) fail("too-large");
  const opened = await openInvitation(qrPayload, {now});
  return {
    qrPayload,
    sessionId: opened.sessionId,
    expiresAt: opened.expiresAt,
    protocolVersion: PROTOCOL_VERSION
  };
}

export async function openInvitation(qrPayload, options = {}) {
  const now = options.now ?? Date.now();
  if (!Number.isSafeInteger(now) || now < 0) fail("invalid-invitation");
  if (typeof qrPayload !== "string" || !qrPayload || byteLength(qrPayload) > LIMITS.maxQrBytes) fail("invalid-invitation");
  const parts = qrPayload.split(".");
  if (parts.length !== 3 || parts[0] !== INVITATION_PREFIX) fail("invalid-invitation");
  const secretBytes = b64urlDecode(parts[1], LIMITS.secretBytes);
  if (secretBytes.length !== LIMITS.secretBytes) fail("invalid-invitation");
  if (!/^[0-9]+$/.test(parts[2])) fail("invalid-invitation");
  const expiresAt = Number(parts[2]);
  if (!Number.isSafeInteger(expiresAt) || expiresAt <= now) fail("invitation-expired");
  if (expiresAt - now > LIMITS.sessionTtlMs) fail("invalid-invitation");
  const sessionIdBytes = await sha256(concatBytes(encoder.encode(SESSION_INFO), secretBytes));
  const sessionId = b64urlEncode(sessionIdBytes.slice(0, LIMITS.sessionIdBytes));
  return {
    qrPayload,
    secretBytes,
    sessionId,
    expiresAt,
    protocolVersion: PROTOCOL_VERSION
  };
}

export class SecurePairing {
  #role;
  #sessionId;
  #expiresAt;
  #now;
  #random;
  #messageTtlMs;
  #sendKey;
  #recvKey;
  #sendSeq = 0;
  #recvSeq = 0;
  #sendCount = 0;
  #recvCount = 0;
  #usedIds = new Set();
  #usedIvs = new Set();
  #state = "idle";
  #offer = null;
  #answer = null;
  #closed = false;
  #queue = Promise.resolve();
  #epoch = 0;
  #closeReason = null;

  constructor(fields) {
    this.#role = fields.role;
    this.#sessionId = fields.sessionId;
    this.#expiresAt = fields.expiresAt;
    this.#now = fields.now;
    this.#random = fields.random;
    this.#messageTtlMs = fields.messageTtlMs;
    this.#sendKey = fields.sendKey;
    this.#recvKey = fields.recvKey;
  }

  static async fromQR(options = {}) {
    const role = options.role;
    if (!isRole(role)) fail("invalid-role");
    const now = typeof options.now === "function" ? options.now : () => (options.now ?? Date.now());
    const random = options.random === undefined ? secureRandom : options.random;
    if (typeof random !== "function") fail("invalid-random");
    const messageTtlMs = options.messageTtlMs ?? LIMITS.messageTtlMs;
    if (!Number.isSafeInteger(messageTtlMs) || messageTtlMs <= 0 || messageTtlMs > LIMITS.messageTtlMs) {
      fail("invalid-invitation");
    }
    const opened = await openInvitation(options.qrPayload, {now: now()});
    const sessionIdBytes = b64urlDecode(opened.sessionId, LIMITS.sessionIdBytes);
    const keys = await deriveKeys(opened.secretBytes, sessionIdBytes);
    const isMac = role === ROLES.MAC;
    return new SecurePairing({
      role,
      sessionId: opened.sessionId,
      expiresAt: opened.expiresAt,
      now,
      random,
      messageTtlMs,
      sendKey: isMac ? keys.macToPhone : keys.phoneToMac,
      recvKey: isMac ? keys.phoneToMac : keys.macToPhone
    });
  }

  get role() {
    return this.#role;
  }

  get peerRole() {
    return PEER[this.#role];
  }

  get state() {
    return this.#state;
  }

  get paired() {
    return this.#state === "paired";
  }

  get closed() {
    return this.#closed;
  }

  get sessionId() {
    return this.#sessionId;
  }

  get expiresAt() {
    return this.#expiresAt;
  }

  #assertRole(expected) {
    if (this.#role !== expected) fail("invalid-role");
  }

  #assertOpen() {
    if (this.#closed) fail("closed");
  }

  #assertEpoch(epoch) {
    if (this.#closed || epoch !== this.#epoch) fail("closed");
  }

  #clock() {
    const now = this.#now();
    if (!Number.isSafeInteger(now) || now < 0) fail("invalid-time");
    if (now >= this.#expiresAt) fail("session-expired");
    return now;
  }

  #newId() {
    for (let attempt = 0; attempt < 8; attempt++) {
      const bytes = randomBytes(this.#random, LIMITS.messageIdBytes);
      const id = b64urlEncode(bytes);
      if (!this.#usedIds.has(id)) return id;
    }
    fail("invalid-random");
  }

  #newIv() {
    for (let attempt = 0; attempt < 8; attempt++) {
      const bytes = randomBytes(this.#random, LIMITS.ivBytes);
      const iv = b64urlEncode(bytes);
      if (!this.#usedIvs.has(iv)) return iv;
    }
    fail("invalid-random");
  }

  #enqueue(operation) {
    const run = this.#queue.then(operation, operation);
    this.#queue = run.then(() => undefined, () => undefined);
    return run;
  }

  #assertLive(envelope) {
    const now = this.#clock();
    if (envelope.exp <= now) fail("expired");
    if (envelope.exp > this.#expiresAt) fail("invalid-envelope");
  }

  #markClosed(reason) {
    if (this.#closed) return false;
    this.#closed = true;
    this.#epoch += 1;
    this.#state = "cancelled";
    this.#closeReason = reason;
    return true;
  }

  #commitReceive(envelope) {
    if (envelope.seq !== this.#recvSeq + 1) fail("out-of-order");
    if (this.#usedIds.has(envelope.id) || this.#usedIvs.has(envelope.iv)) fail("replayed");
    this.#recvSeq = envelope.seq;
    this.#recvCount += 1;
    this.#usedIds.add(envelope.id);
    this.#usedIvs.add(envelope.iv);
  }

  close(reason = "closed") {
    const alreadyClosed = this.#closed;
    if (!alreadyClosed) this.#markClosed(typeof reason === "string" ? reason : "closed");
    return {closed: true, alreadyClosed, reason: this.#closeReason};
  }

  async #seal(type, payload, epoch) {
    this.#assertEpoch(epoch);
    if (this.#sendCount >= LIMITS.maxMessagesPerDirection) fail("message-limit");
    const now = this.#clock();
    const seq = this.#sendSeq + 1;
    if (seq > LIMITS.maxSequence) fail("sequence-limit");
    const exp = Math.min(now + this.#messageTtlMs, this.#expiresAt);
    if (exp <= now) fail("session-expired");
    const id = this.#newId();
    const iv = this.#newIv();
    const envelope = {
      v: PROTOCOL_VERSION,
      sessionId: this.#sessionId,
      from: this.#role,
      to: this.peerRole,
      type,
      seq,
      exp,
      id,
      iv,
      ct: ""
    };
    const aad = encodeAad(envelope);
    const ciphertext = await cryptoImpl.subtle.encrypt(
      {name: "AES-GCM", iv: b64urlDecode(iv, LIMITS.ivBytes), additionalData: aad},
      this.#sendKey,
      encoder.encode(JSON.stringify(payload))
    );
    this.#assertEpoch(epoch);
    this.#assertLive(envelope);
    envelope.ct = b64urlEncode(new Uint8Array(ciphertext));
    encodeEnvelope(envelope);
    this.#sendSeq = seq;
    this.#sendCount += 1;
    this.#usedIds.add(id);
    this.#usedIvs.add(iv);
    return envelope;
  }

  async #open(envelope, expectedType, epoch) {
    this.#assertEpoch(epoch);
    if (envelope.type !== expectedType) fail("wrong-type");
    if (envelope.sessionId !== this.#sessionId) fail("wrong-session");
    if (envelope.from !== this.peerRole || envelope.to !== this.#role) fail("wrong-role");
    const now = this.#clock();
    if (envelope.exp <= now) fail("expired");
    if (envelope.exp > this.#expiresAt) fail("invalid-envelope");
    if (this.#usedIds.has(envelope.id) || this.#usedIvs.has(envelope.iv)) fail("replayed");
    if (this.#recvSeq + 1 !== envelope.seq) fail("out-of-order");
    if (this.#recvCount >= LIMITS.maxMessagesPerDirection) fail("message-limit");
    let plaintext;
    try {
      plaintext = await cryptoImpl.subtle.decrypt(
        {
          name: "AES-GCM",
          iv: b64urlDecode(envelope.iv, LIMITS.ivBytes),
          additionalData: encodeAad(envelope)
        },
        this.#recvKey,
        b64urlDecode(envelope.ct, LIMITS.maxEnvelopeBytes)
      );
    } catch {
      fail("auth-failed");
    }
    this.#assertEpoch(epoch);
    this.#assertLive(envelope);
    let payload;
    try {
      payload = JSON.parse(decoder.decode(plaintext));
    } catch {
      fail("invalid-envelope");
    }
    if (!isPlainObject(payload) || payload.sessionId !== this.#sessionId) fail("invalid-envelope");
    if (payload.role !== envelope.from) fail("wrong-role");
    return payload;
  }

  async sealOffer(sdp) {
    return this.#enqueue(async () => {
      const epoch = this.#epoch;
      this.#assertRole(ROLES.MAC);
      this.#assertOpen();
      if (this.#state !== "idle" || this.#offer) fail("invalid-state");
      const description = descriptionFromSdp(sdp);
      const envelope = await this.#seal(MESSAGE_TYPES.OFFER, {
        role: ROLES.MAC,
        sessionId: this.#sessionId,
        sdp: description.sdp,
        fingerprint: description.fingerprint
      }, epoch);
      this.#assertEpoch(epoch);
      this.#offer = {
        id: envelope.id,
        fingerprint: description.fingerprint,
        sdp: description.sdp,
        candidates: description.candidates
      };
      this.#state = "offer-sent";
      return envelope;
    });
  }

  async acceptOffer(envelope) {
    return this.#enqueue(async () => {
      const epoch = this.#epoch;
      this.#assertRole(ROLES.PHONE);
      this.#assertOpen();
      if (this.#state !== "idle" || this.#offer) fail("invalid-state");
      const decoded = normalizeEnvelope(envelope);
      const payload = await this.#open(decoded, MESSAGE_TYPES.OFFER, epoch);
      const description = validateDescriptionPayload(payload, ROLES.MAC, this.#sessionId);
      this.#assertEpoch(epoch);
      this.#assertLive(decoded);
      this.#commitReceive(decoded);
      this.#offer = {
        id: decoded.id,
        fingerprint: description.fingerprint,
        sdp: description.sdp,
        candidates: description.candidates
      };
      this.#state = "offer-received";
      return {
        envelopeId: decoded.id,
        sdp: description.sdp,
        candidates: [...description.candidates],
        fingerprint: description.fingerprint
      };
    });
  }

  async sealAnswer(sdp) {
    return this.#enqueue(async () => {
      const epoch = this.#epoch;
      this.#assertRole(ROLES.PHONE);
      this.#assertOpen();
      if (this.#state !== "offer-received" || !this.#offer || this.#answer) fail("invalid-state");
      const description = descriptionFromSdp(sdp);
      const envelope = await this.#seal(MESSAGE_TYPES.ANSWER, {
        role: ROLES.PHONE,
        sessionId: this.#sessionId,
        sdp: description.sdp,
        fingerprint: description.fingerprint,
        answerTo: this.#offer.id,
        macFingerprint: this.#offer.fingerprint
      }, epoch);
      this.#assertEpoch(epoch);
      this.#answer = {
        id: envelope.id,
        fingerprint: description.fingerprint,
        sdp: description.sdp,
        candidates: description.candidates
      };
      this.#state = "answer-sent";
      return envelope;
    });
  }

  async acceptAnswer(envelope) {
    return this.#enqueue(async () => {
      const epoch = this.#epoch;
      this.#assertRole(ROLES.MAC);
      this.#assertOpen();
      if (this.#state !== "offer-sent" || !this.#offer || this.#answer) fail("invalid-state");
      const decoded = normalizeEnvelope(envelope);
      const payload = await this.#open(decoded, MESSAGE_TYPES.ANSWER, epoch);
      const description = validateDescriptionPayload(payload, ROLES.PHONE, this.#sessionId);
      if (payload.answerTo !== this.#offer.id) fail("answer-mismatch");
      if (payload.macFingerprint !== this.#offer.fingerprint) fail("fingerprint-mismatch");
      this.#assertEpoch(epoch);
      this.#assertLive(decoded);
      this.#commitReceive(decoded);
      this.#answer = {
        id: decoded.id,
        fingerprint: description.fingerprint,
        sdp: description.sdp,
        candidates: description.candidates
      };
      this.#state = "paired";
      return {
        envelopeId: decoded.id,
        sdp: description.sdp,
        candidates: [...description.candidates],
        fingerprint: description.fingerprint,
        offerFingerprint: this.#offer.fingerprint
      };
    });
  }

  async sealCancel(reason = "cancelled") {
    return this.#enqueue(async () => {
      const epoch = this.#epoch;
      this.#assertOpen();
      if (typeof reason !== "string" || byteLength(reason) > LIMITS.maxCancelReasonBytes) fail("too-large");
      try {
        const envelope = await this.#seal(MESSAGE_TYPES.CANCEL, {
          role: this.#role,
          sessionId: this.#sessionId,
          reason
        }, epoch);
        this.#assertEpoch(epoch);
        this.#markClosed("local-cancel");
        return envelope;
      } catch (error) {
        if (!this.#closed) this.#markClosed("local-cancel");
        throw error;
      }
    });
  }

  async acceptCancel(envelope) {
    return this.#enqueue(async () => {
      const epoch = this.#epoch;
      this.#assertOpen();
      const decoded = normalizeEnvelope(envelope);
      const payload = await this.#open(decoded, MESSAGE_TYPES.CANCEL, epoch);
      if (payload.role !== this.peerRole) fail("wrong-role");
      if (typeof payload.reason !== "string" || byteLength(payload.reason) > LIMITS.maxCancelReasonBytes) fail("too-large");
      this.#assertEpoch(epoch);
      this.#assertLive(decoded);
      this.#commitReceive(decoded);
      this.#markClosed("remote-cancel");
      return {cancelled: true, reason: payload.reason, envelopeId: decoded.id};
    });
  }

  get closeReason() {
    return this.#closeReason;
  }
}
