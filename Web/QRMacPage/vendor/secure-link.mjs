import {ROLES, SecurePairing, decodeEnvelope} from "../stage2/secure-pairing.mjs";

export const QR_VERSION = 1;
export const QR_PREFIX = "s3q1";
export const LINK_LIMITS = Object.freeze({
  relaySessionIdLength: 22,
  bearerLength: 43,
  maxLinkBytes: 2048,
  maxQrLifetimeMs: 10 * 60 * 1000,
  maxRequests: 256,
  maxPolls: 120,
  pollDelayMs: 100,
  requestTimeoutMs: 8000
});

export class LinkError extends Error {
  constructor(code, message = code) {
    super(message);
    this.name = "LinkError";
    this.code = code;
  }
}

function fail(code, message = code) {
  throw new LinkError(code, message);
}

function base64urlEncode(bytes) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function base64urlDecode(text, maxBytes) {
  if (typeof text !== "string" || !text || !/^[A-Za-z0-9_-]+$/.test(text) || text.length > maxBytes * 2) {
    fail("invalid-qr");
  }
  const padded = text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4);
  let binary;
  try {
    binary = atob(padded);
  } catch {
    fail("invalid-qr");
  }
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  if (bytes.length > maxBytes || base64urlEncode(bytes) !== text) fail("invalid-qr");
  return bytes;
}

function validLength(value, length) {
  return typeof value === "string" && value.length === length && /^[A-Za-z0-9_-]+$/.test(value);
}

function validPairingPayload(value) {
  return typeof value === "string" && value.length >= 60 && value.length <= 1024 && /^seqpair1\.[A-Za-z0-9_-]+\.[0-9]+$/.test(value);
}

export function validateConfig(config) {
  if (!config || typeof config !== "object") fail("invalid-config");
  let page;
  let relay;
  try {
    page = new URL(config.pageUrl);
    relay = new URL(config.relayOrigin);
  } catch {
    fail("invalid-config");
  }
  if (page.protocol !== "https:" || relay.protocol !== "https:") fail("invalid-config");
  if (page.pathname === "/" || page.pathname.endsWith("/")) fail("invalid-config");
  if (page.search !== "" || page.hash !== "") fail("invalid-config");
  if (relay.pathname !== "/" || relay.search !== "" || relay.hash !== "") fail("invalid-config");
  if (config.pageOrigin !== page.origin || config.relayOrigin !== relay.origin) fail("invalid-config");
  return {
    pageUrl: page.origin + page.pathname,
    pageOrigin: page.origin,
    pagePath: page.pathname,
    qrPageUrl: page.origin + page.pathname + "?role=phone",
    relayOrigin: relay.origin
  };
}

export function encodeQrLink(config, fields) {
  const trusted = validateConfig(config);
  if (!fields || typeof fields !== "object") fail("invalid-qr");
  if (!validLength(fields.relaySessionId, LINK_LIMITS.relaySessionIdLength)) fail("invalid-qr");
  if (!validLength(fields.phoneBearer, LINK_LIMITS.bearerLength)) fail("invalid-qr");
  if (!validPairingPayload(fields.pairingQrPayload)) fail("invalid-qr");
  if (!Number.isSafeInteger(fields.expiresAt) || fields.expiresAt <= 0) fail("invalid-qr");
  if (fields.sampleRate !== 44100 && fields.sampleRate !== 48000) fail("invalid-qr");
  const payload = {
    v: QR_VERSION,
    sid: fields.relaySessionId,
    cap: fields.phoneBearer,
    pair: fields.pairingQrPayload,
    exp: fields.expiresAt,
    rate: fields.sampleRate
  };
  const fragment = QR_PREFIX + "." + base64urlEncode(new TextEncoder().encode(JSON.stringify(payload)));
  const link = trusted.qrPageUrl + "#" + fragment;
  if (new TextEncoder().encode(link).length > LINK_LIMITS.maxLinkBytes) fail("too-large");
  return link;
}

function abortError() {
  return new DOMException("Aborted", "AbortError");
}

export function createRelayClient(options) {
  const {
    relayOrigin,
    sessionId,
    bearer,
    role,
    fetchImpl = fetch,
    signal,
    maxRequests = LINK_LIMITS.maxRequests,
    requestTimeoutMs = LINK_LIMITS.requestTimeoutMs
  } = options || {};
  let trusted;
  try {
    trusted = new URL(relayOrigin);
  } catch {
    fail("invalid-config");
  }
  if (trusted.protocol !== "https:" || trusted.pathname !== "/" || trusted.search !== "" || trusted.hash !== "") fail("invalid-config");
  if (!validLength(sessionId, LINK_LIMITS.relaySessionIdLength)) fail("invalid-session");
  if (!validLength(bearer, LINK_LIMITS.bearerLength)) fail("invalid-bearer");
  if (role !== ROLES.MAC && role !== ROLES.PHONE) fail("invalid-role");
  if (!Number.isSafeInteger(requestTimeoutMs) || requestTimeoutMs <= 0) fail("invalid-config");
  let requests = 0;
  let stopped = false;
  const headers = {"Authorization": "Bearer " + bearer, "X-Pairing-Role": role};

  async function request(path, init = {}) {
    if (stopped) fail("stopped");
    if (signal?.aborted) throw abortError();
    requests += 1;
    if (requests > maxRequests) fail("request-limit");
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), requestTimeoutMs);
    const onOuterAbort = () => controller.abort();
    signal?.addEventListener("abort", onOuterAbort, {once: true});
    const deadline = new Promise((_, reject) => {
      controller.signal.addEventListener("abort", () => reject(abortError()), {once: true});
    });
    try {
      let response;
      let text;
      try {
        response = await Promise.race([
          fetchImpl(trusted.origin + path, {
            ...init,
            headers: {...headers, ...(init.headers || {})},
            signal: controller.signal,
            cache: "no-store",
            credentials: "omit",
            redirect: "error"
          }),
          deadline
        ]);
        if (!response) fail("relay-error");
        text = await Promise.race([response.text(), deadline]);
      } catch (error) {
        if (error instanceof LinkError) throw error;
        if (signal?.aborted || controller.signal.aborted) {
          if (signal?.aborted) throw abortError();
          fail("request-timeout");
        }
        fail("relay-unreachable");
      }
      if (signal?.aborted) throw abortError();
      if (controller.signal.aborted) fail("request-timeout");
      let body = null;
      try {
        body = text ? JSON.parse(text) : null;
      } catch {
        body = null;
      }
      if (!response.ok) {
        let code = "relay-error";
        if (typeof body?.error === "string") code = body.error;
        fail(code);
      }
      return body;
    } finally {
      clearTimeout(timer);
      signal?.removeEventListener("abort", onOuterAbort);
    }
  }

  return {
    get requests() {
      return requests;
    },
    async read(after) {
      if (!Number.isSafeInteger(after) || after < 0) fail("invalid-position");
      const body = await request(`/v1/sessions/${encodeURIComponent(sessionId)}/messages?after=${after}`);
      if (!body || !Array.isArray(body.messages)) fail("invalid-mailbox");
      if (body.messages.length > LINK_LIMITS.maxRequests) fail("invalid-mailbox");
      let expected = after + 1;
      const messages = body.messages.map(message => {
        const decoded = decodeEnvelope(JSON.stringify(message));
        if (decoded.seq !== expected) fail("out-of-order");
        expected += 1;
        return decoded;
      });
      return {messages, next: body.next};
    },
    async send(envelope) {
      const decoded = decodeEnvelope(JSON.stringify(envelope));
      const body = await request(`/v1/sessions/${encodeURIComponent(sessionId)}/messages`, {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify(decoded)
      });
      if (!body || body.accepted !== true) fail("invalid-send");
      return body;
    },
    stop() {
      stopped = true;
    }
  };
}

export function pairIsDirect(stats) {
  const pair = stats?.pair;
  const selection = stats?.selection;
  if (!pair || !selection) return false;
  if (selection.source !== "transport-selected-id") return false;
  if (selection.dtlsState !== "connected") return false;
  if (selection.selectedTransportCount !== 1 || selection.transportCount !== 1) return false;
  if (typeof pair.id !== "string" || pair.id !== selection.selectedCandidatePairId) return false;
  if (pair.nominated !== true) return false;
  if (pair.state !== "succeeded" || pair.protocol !== "udp") return false;
  if (!["host", "prflx"].includes(pair.localType) || !["host", "prflx"].includes(pair.remoteType)) return false;
  if (stats.relayCandidates !== 0) return false;
  return true;
}
