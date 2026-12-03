export const MEASUREMENT_PROTOCOL_VERSION = 1;

export const MEASUREMENT_LIMITS = Object.freeze({
  sampleRates: Object.freeze([44100, 48000]),
  channels: 1,
  bitsPerSample: 16,
  blockBytes: 4096,
  maxUnackedBlocks: 4,
  maxBlocks: 1024,
  maxBytes: 4 * 1024 * 1024,
  maxFrames: 2 * 1024 * 1024,
  minDurationMs: 1500,
  maxDurationMs: 30000,
  ttlMs: 120000,
  maxClockSkewMs: 1000,
  registryMaxEntries: 256,
  pairingSessionTtlMs: 600000,
  idBytes: 16,
  idLength: 22,
  headerBytes: 30
});

const ID_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
const FRAME_MAGIC = "S3B1";
const FRAME_TYPE_BLOCK = 1;
const FRAME_ROLE_PHONE = 1;

export class MeasurementError extends Error {
  constructor(code, message = code) {
    super(message);
    this.name = "MeasurementError";
    this.code = code;
  }
}

function fail(code, message = code) {
  throw new MeasurementError(code, message);
}

export function encodeMeasurementId(bytes) {
  if (!(bytes instanceof Uint8Array) || bytes.length !== MEASUREMENT_LIMITS.idBytes) fail("invalid-measurement-id");
  let output = "";
  let buffer = 0;
  let bits = 0;
  for (const byte of bytes) {
    buffer = (buffer << 8) | byte;
    bits += 8;
    while (bits >= 6) {
      bits -= 6;
      output += ID_ALPHABET[(buffer >> bits) & 63];
    }
  }
  if (bits > 0) output += ID_ALPHABET[(buffer << (6 - bits)) & 63];
  return output;
}

export function decodeMeasurementId(text) {
  if (typeof text !== "string" || text.length !== MEASUREMENT_LIMITS.idLength) fail("invalid-measurement-id");
  let buffer = 0;
  let bits = 0;
  const bytes = [];
  for (const char of text) {
    const value = ID_ALPHABET.indexOf(char);
    if (value < 0) fail("invalid-measurement-id");
    buffer = (buffer << 6) | value;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      bytes.push((buffer >> bits) & 255);
    }
  }
  if (bytes.length !== MEASUREMENT_LIMITS.idBytes) fail("invalid-measurement-id");
  const canonical = encodeMeasurementId(Uint8Array.from(bytes));
  if (canonical !== text) fail("invalid-measurement-id");
  return Uint8Array.from(bytes);
}

function readAscii(source, offset, length) {
  let text = "";
  for (let index = 0; index < length; index++) text += String.fromCharCode(source[offset + index]);
  return text;
}

function assertSampleRate(sampleRate) {
  if (!MEASUREMENT_LIMITS.sampleRates.includes(sampleRate)) fail("unsupported-sample-rate");
}

function assertToken(token) {
  if (typeof token !== "string" || !/^[A-Za-z0-9_-]{22}$/.test(token)) fail("invalid-token");
}

function frameDurationMs(frameCount, sampleRate) {
  return (frameCount * 1000) / sampleRate;
}

export function validateWav(wav) {
  if (!(wav instanceof Uint8Array) || wav.length < 44) fail("invalid-wav");
  if (wav.length > MEASUREMENT_LIMITS.maxBytes) fail("too-large");
  const view = new DataView(wav.buffer, wav.byteOffset, wav.byteLength);
  if (readAscii(wav, 0, 4) !== "RIFF" || readAscii(wav, 8, 4) !== "WAVE") fail("invalid-wav");
  if (view.getUint32(4, true) !== wav.length - 8) fail("invalid-wav");
  if (readAscii(wav, 12, 4) !== "fmt " || view.getUint32(16, true) !== 16) fail("invalid-wav");
  if (view.getUint16(20, true) !== 1) fail("invalid-wav");
  if (view.getUint16(22, true) !== MEASUREMENT_LIMITS.channels) fail("invalid-wav");
  const sampleRate = view.getUint32(24, true);
  if (!MEASUREMENT_LIMITS.sampleRates.includes(sampleRate)) fail("invalid-wav");
  if (view.getUint32(28, true) !== sampleRate * 2) fail("invalid-wav");
  if (view.getUint16(32, true) !== 2) fail("invalid-wav");
  if (view.getUint16(34, true) !== MEASUREMENT_LIMITS.bitsPerSample) fail("invalid-wav");
  if (readAscii(wav, 36, 4) !== "data") fail("invalid-wav");
  const dataBytes = view.getUint32(40, true);
  if (dataBytes !== wav.length - 44 || dataBytes % 2 !== 0) fail("invalid-wav");
  const frameCount = dataBytes / 2;
  if (frameCount > MEASUREMENT_LIMITS.maxFrames) fail("too-many-frames");
  const durationMs = frameDurationMs(frameCount, sampleRate);
  if (durationMs < MEASUREMENT_LIMITS.minDurationMs || durationMs > MEASUREMENT_LIMITS.maxDurationMs) fail("invalid-wav");
  return {sampleRate, frameCount, durationMs, dataBytes};
}

export function decodeBlockFrame(frame, measurementId) {
  const id = decodeMeasurementId(measurementId);
  if (!(frame instanceof Uint8Array)) fail("invalid-frame");
  if (frame.length < MEASUREMENT_LIMITS.headerBytes + 1) fail("invalid-frame");
  if (frame.length > MEASUREMENT_LIMITS.headerBytes + MEASUREMENT_LIMITS.blockBytes) fail("invalid-frame");
  if (readAscii(frame, 0, 4) !== FRAME_MAGIC) fail("invalid-frame");
  if (frame[4] !== MEASUREMENT_PROTOCOL_VERSION || frame[5] !== FRAME_TYPE_BLOCK || frame[6] !== FRAME_ROLE_PHONE || frame[7] !== 0) fail("invalid-frame");
  for (let index = 0; index < id.length; index++) {
    if (frame[8 + index] !== id[index]) fail("invalid-frame");
  }
  const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
  const sequence = view.getUint32(24, false);
  const payloadLength = view.getUint16(28, false);
  if (sequence < 1 || payloadLength < 1 || payloadLength > MEASUREMENT_LIMITS.blockBytes) fail("invalid-frame");
  if (frame.length !== MEASUREMENT_LIMITS.headerBytes + payloadLength) fail("invalid-frame");
  return {sequence, payload: frame.slice(MEASUREMENT_LIMITS.headerBytes)};
}

function assertAuthorized(authorization) {
  if (!authorization || authorization.approved !== true || authorization.directPair !== true || authorization.pairingLive !== true || authorization.channelOpen !== true) fail("unauthorized");
}

function assertKeys(message, fields) {
  const expected = ["v", "type", "role", "to", "measurementId", "exp", ...fields];
  const keys = Object.keys(message);
  if (keys.length !== expected.length || !expected.every(key => Object.hasOwn(message, key))) fail("invalid-message");
}

function validateMessage(message, {type, role, to, measurementId, expiresAt, fields = []}) {
  if (!message || typeof message !== "object" || Array.isArray(message)) fail("invalid-message");
  assertKeys(message, fields);
  if (message.v !== MEASUREMENT_PROTOCOL_VERSION) fail("invalid-version");
  if (message.type !== type || message.role !== role || message.to !== to) fail("invalid-message");
  if (message.measurementId !== measurementId) fail("invalid-measurement-id");
  if (!Number.isSafeInteger(message.exp) || message.exp !== expiresAt) fail("invalid-message");
}

async function sha256(bytes) {
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return new Uint8Array(digest);
}

function toHex(bytes) {
  return Array.from(bytes, byte => byte.toString(16).padStart(2, "0")).join("");
}

const TERMINAL_STATES = new Set(["completed", "cancelled", "closed", "expired", "failed"]);

export function createMeasurementRegistry(options = {}) {
  const {
    maxEntries = MEASUREMENT_LIMITS.registryMaxEntries,
    historyTtlMs = MEASUREMENT_LIMITS.pairingSessionTtlMs,
    now = () => Date.now()
  } = options;
  if (!Number.isSafeInteger(maxEntries) || maxEntries <= 0) fail("invalid-config");
  if (!Number.isSafeInteger(historyTtlMs) || historyTtlMs <= 0) fail("invalid-config");
  let active = null;
  const used = new Map();
  function prune() {
    const current = now();
    for (const [measurementId, expiresAt] of used) {
      if (expiresAt <= current) used.delete(measurementId);
    }
  }
  return {
    reserve(measurementId) {
      decodeMeasurementId(measurementId);
      prune();
      if (active !== null) fail("measurement-active");
      if (used.has(measurementId)) fail("measurement-reused");
      if (used.size >= maxEntries) fail("registry-full");
      used.set(measurementId, now() + historyTtlMs);
      active = measurementId;
    },
    release(measurementId) {
      if (active === measurementId) active = null;
    },
    assertActive(measurementId) {
      if (active !== measurementId) fail("measurement-not-active");
    },
    get size() {
      return used.size;
    }
  };
}

export function createMacMeasurement(options = {}) {
  const {
    measurementId,
    sampleRate,
    authorization,
    registry,
    now = () => Date.now(),
    ttlMs = MEASUREMENT_LIMITS.ttlMs
  } = options;
  assertAuthorized(authorization);
  assertSampleRate(sampleRate);
  if (!registry || typeof registry.reserve !== "function") fail("missing-registry");
  if (!Number.isSafeInteger(ttlMs) || ttlMs <= 0 || ttlMs > MEASUREMENT_LIMITS.ttlMs) fail("invalid-ttl");
  const startedAt = now();
  const expiresAt = startedAt + ttlMs;
  registry.reserve(measurementId);
  let state = "awaiting-ready";
  let chunks = [];
  let receivedBytes = 0;
  let expectedSequence = 1;
  let lastPayloadLength = null;
  let sweepToken = null;

  function isTerminal() {
    return TERMINAL_STATES.has(state);
  }

  function clear() {
    chunks = [];
    receivedBytes = 0;
    expectedSequence = 1;
    lastPayloadLength = null;
    sweepToken = null;
  }

  function terminal(next) {
    if (isTerminal()) return;
    state = next;
    clear();
    registry.release(measurementId);
  }

  function failNow(code) {
    terminal("failed");
    throw new MeasurementError(code);
  }

  function assertLive() {
    if (now() >= expiresAt) {
      terminal("expired");
      throw new MeasurementError("expired");
    }
  }

  function assertState(expected) {
    if (state !== expected) failNow("invalid-state");
  }

  function message(type, role, to, fields = {}) {
    return {v: MEASUREMENT_PROTOCOL_VERSION, type, role, to, measurementId, exp: expiresAt, ...fields};
  }

  function grantMessage() {
    assertLive();
    assertState("awaiting-ready");
    return message("grant", "mac", "phone", {sampleRate, iat: startedAt});
  }

  function acceptReady(ready) {
    assertLive();
    assertState("awaiting-ready");
    try {
      validateMessage(ready, {type: "ready", role: "phone", to: "mac", measurementId, expiresAt, fields: ["sampleRate"]});
    } catch (error) {
      failNow(error?.code || "invalid-message");
    }
    if (ready.sampleRate !== sampleRate) failNow("recording-not-ready");
    state = "ready";
    return true;
  }

  function permitSweep(token) {
    assertLive();
    assertState("ready");
    assertToken(token);
    sweepToken = token;
    state = "awaiting-recording-start";
    return message("sweep", "mac", "phone", {token});
  }

  function acceptRecordingStarted(recordingStarted) {
    assertLive();
    assertState("awaiting-recording-start");
    try {
      validateMessage(recordingStarted, {
        type: "recording-started",
        role: "phone",
        to: "mac",
        measurementId,
        expiresAt,
        fields: ["token"]
      });
      assertToken(recordingStarted.token);
    } catch (error) {
      failNow(error?.code || "invalid-recording-start");
    }
    if (sweepToken === null || recordingStarted.token !== sweepToken) failNow("invalid-recording-start");
    sweepToken = null;
    state = "awaiting-blocks";
    return true;
  }

  function acceptBlock(frame) {
    if (state === "finishing") throw new MeasurementError("unexpected-block");
    assertLive();
    if (state !== "awaiting-blocks" && state !== "receiving") failNow("invalid-state");
    let decoded;
    try {
      decoded = decodeBlockFrame(frame, measurementId);
    } catch (error) {
      failNow(error?.code || "invalid-frame");
    }
    if (decoded.sequence !== expectedSequence) failNow("unexpected-sequence");
    if (expectedSequence > MEASUREMENT_LIMITS.maxBlocks) failNow("too-many-blocks");
    if (lastPayloadLength !== null && lastPayloadLength !== MEASUREMENT_LIMITS.blockBytes) failNow("noncanonical-block");
    if (receivedBytes + decoded.payload.length > MEASUREMENT_LIMITS.maxBytes) failNow("too-large");
    if ((receivedBytes + decoded.payload.length) / 2 > MEASUREMENT_LIMITS.maxFrames) failNow("too-many-frames");
    chunks.push(decoded.payload);
    receivedBytes += decoded.payload.length;
    lastPayloadLength = decoded.payload.length;
    expectedSequence += 1;
    state = "receiving";
    return message("ack", "mac", "phone", {sequence: decoded.sequence, receivedBytes});
  }

  async function finish(complete) {
    assertLive();
    if (state !== "receiving") failNow("invalid-state");
    state = "finishing";
    try {
      validateMessage(complete, {type: "complete", role: "phone", to: "mac", measurementId, expiresAt, fields: ["totalBytes", "blockCount", "sha256"]});
    } catch (error) {
      failNow(error?.code || "invalid-message");
    }
    if (!Number.isSafeInteger(complete.totalBytes) || complete.totalBytes !== receivedBytes) failNow("size-mismatch");
    if (!Number.isSafeInteger(complete.blockCount) || complete.blockCount !== expectedSequence - 1) failNow("size-mismatch");
    if (complete.blockCount > MEASUREMENT_LIMITS.maxBlocks) failNow("too-many-blocks");
    if (complete.totalBytes > MEASUREMENT_LIMITS.maxBytes) failNow("too-large");
    if (typeof complete.sha256 !== "string" || !/^[0-9a-f]{64}$/.test(complete.sha256)) failNow("invalid-message");
    const bytes = new Uint8Array(receivedBytes);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.length;
    }
    let hash;
    try {
      hash = await sha256(bytes);
    } catch {
      failNow("digest-failed");
    }
    if (state !== "finishing") {
      if (state === "expired") throw new MeasurementError("expired");
      throw new MeasurementError("aborted");
    }
    if (now() >= expiresAt) {
      terminal("expired");
      throw new MeasurementError("expired");
    }
    if (toHex(hash) !== complete.sha256) failNow("hash-mismatch");
    let info;
    try {
      info = validateWav(bytes);
    } catch (error) {
      failNow(error?.code || "invalid-wav");
    }
    if (info.sampleRate !== sampleRate) failNow("unsupported-sample-rate");
    terminal("completed");
    return {wav: bytes, sampleRate: info.sampleRate, frameCount: info.frameCount, durationMs: info.durationMs, sha256: complete.sha256};
  }

  function acceptCancel(cancelMessage) {
    if (isTerminal()) return false;
    assertLive();
    try {
      validateMessage(cancelMessage, {type: "cancel", role: "phone", to: "mac", measurementId, expiresAt, fields: ["reason"]});
    } catch (error) {
      failNow(error?.code || "invalid-message");
    }
    if (typeof cancelMessage.reason !== "string" || cancelMessage.reason.length > 120) failNow("invalid-message");
    terminal("cancelled");
    return true;
  }

  function cancel(reason = "cancelled") {
    if (isTerminal()) return null;
    const cancelMessage = {
      v: MEASUREMENT_PROTOCOL_VERSION,
      type: "cancel",
      role: "mac",
      to: "phone",
      measurementId,
      reason: String(reason).slice(0, 120),
      exp: expiresAt
    };
    terminal("cancelled");
    return cancelMessage;
  }

  function close() {
    if (!isTerminal()) terminal("closed");
  }

  function expire() {
    if (now() >= expiresAt) terminal("expired");
  }

  return {
    get measurementId() {
      return measurementId;
    },
    get sampleRate() {
      return sampleRate;
    },
    get state() {
      return state;
    },
    get expiresAt() {
      return expiresAt;
    },
    get bufferedBytes() {
      return receivedBytes;
    },
    get expectedSequence() {
      return expectedSequence;
    },
    grantMessage,
    acceptReady,
    permitSweep,
    acceptRecordingStarted,
    acceptBlock,
    finish,
    acceptCancel,
    cancel,
    close,
    expire
  };
}
