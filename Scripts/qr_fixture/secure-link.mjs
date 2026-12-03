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
  if (page.pathname !== "/stage3a/peer.html") fail("invalid-config");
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

export function parseQrLink(link, config, now = Date.now()) {
  const trusted = validateConfig(config);
  if (typeof link !== "string" || new TextEncoder().encode(link).length > LINK_LIMITS.maxLinkBytes) fail("too-large");
  let url;
  try {
    url = new URL(link);
  } catch {
    fail("invalid-qr");
  }
  if (url.origin !== trusted.pageOrigin || url.pathname !== trusted.pagePath || url.search !== "?role=phone") {
    fail("wrong-target");
  }
  const hash = url.hash.startsWith("#") ? url.hash.slice(1) : "";
  if (!hash.startsWith(QR_PREFIX + ".")) fail("invalid-qr");
  const encoded = hash.slice(QR_PREFIX.length + 1);
  let payload;
  try {
    payload = JSON.parse(new TextDecoder().decode(base64urlDecode(encoded, LINK_LIMITS.maxLinkBytes)));
  } catch {
    fail("invalid-qr");
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) fail("invalid-qr");
  const keys = Object.keys(payload).sort();
  if (keys.join(",") !== "cap,exp,pair,rate,sid,v") fail("invalid-qr");
  if (payload.v !== QR_VERSION) fail("wrong-version");
  if (!validLength(payload.sid, LINK_LIMITS.relaySessionIdLength)) fail("invalid-qr");
  if (!validLength(payload.cap, LINK_LIMITS.bearerLength)) fail("invalid-qr");
  if (!validPairingPayload(payload.pair)) fail("invalid-qr");
  if (!Number.isSafeInteger(payload.exp) || payload.exp <= now) fail("expired-qr");
  if (payload.exp - now > LINK_LIMITS.maxQrLifetimeMs) fail("invalid-qr");
  if (payload.rate !== 44100 && payload.rate !== 48000) fail("invalid-qr");
  return {
    relaySessionId: payload.sid,
    phoneBearer: payload.cap,
    pairingQrPayload: payload.pair,
    expiresAt: payload.exp,
    sampleRate: payload.rate
  };
}

export function stripFragment(locationLike, historyLike) {
  if (!locationLike || !historyLike || typeof historyLike.replaceState !== "function") fail("invalid-fragment");
  const clean = locationLike.pathname + locationLike.search;
  historyLike.replaceState(null, "", clean);
  return {clean, cleared: locationLike.hash === "" || locationLike.hash === "#"};
}

function abortError() {
  return new DOMException("Aborted", "AbortError");
}

function delay(milliseconds, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(abortError());
      return;
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve();
    }, milliseconds);
    function onAbort() {
      clearTimeout(timer);
      reject(abortError());
    }
    signal?.addEventListener("abort", onAbort, {once: true});
  });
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

export async function createPhoneSession(options) {
  const {
    config,
    link,
    locationLike,
    historyLike,
    now = () => Date.now(),
    fetchImpl = fetch,
    signal,
    maxRequests = LINK_LIMITS.maxRequests
  } = options || {};
  if (signal?.aborted) throw abortError();
  const trusted = validateConfig(config);
  const rawLink = link || (locationLike ? locationLike.origin + locationLike.pathname + locationLike.search + locationLike.hash : "");
  if (locationLike && historyLike) stripFragment(locationLike, historyLike);
  if (signal?.aborted) throw abortError();
  const parsed = parseQrLink(rawLink, config, now());
  const onAbort = () => {
    try {
      pairing?.close?.("aborted");
    } catch {
    }
  };
  let pairing;
  signal?.addEventListener("abort", onAbort, {once: true});
  try {
    pairing = await SecurePairing.fromQR({
      role: ROLES.PHONE,
      qrPayload: parsed.pairingQrPayload,
      now,
      random: options?.random,
      messageTtlMs: options?.messageTtlMs
    });
  } catch (error) {
    if (signal?.aborted) throw abortError();
    throw error;
  } finally {
    signal?.removeEventListener("abort", onAbort);
  }
  if (signal?.aborted) {
    try {
      pairing.close("aborted");
    } catch {
    }
    throw abortError();
  }
  const relay = createRelayClient({
    relayOrigin: trusted.relayOrigin,
    sessionId: parsed.relaySessionId,
    bearer: parsed.phoneBearer,
    role: ROLES.PHONE,
    fetchImpl,
    signal,
    maxRequests
  });
  return {config: trusted, parsed, pairing, relay, fragmentCleared: Boolean(locationLike && (locationLike.hash === "" || locationLike.hash === "#"))};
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

export function transmissionAllowed({approved, channelOpen, pairDirect, pairingLive, stopped, payloadSeen}) {
  return approved === true && channelOpen === true && pairDirect === true && pairingLive === true && stopped === false && payloadSeen === false;
}

export async function waitForOffer(client, pairing, options = {}) {
  const {
    after = 0,
    maxPolls = LINK_LIMITS.maxPolls,
    pollDelay = LINK_LIMITS.pollDelayMs,
    signal
  } = options;
  const abortNow = () => {
    try {
      pairing?.close?.("aborted");
    } catch {
    }
    throw abortError();
  };
  let cursor = after;
  for (let polls = 0; polls < maxPolls; polls += 1) {
    if (signal?.aborted) abortNow();
    const mailbox = await client.read(cursor);
    if (signal?.aborted) abortNow();
    if (mailbox.messages.length > 1) fail("unexpected-batch");
    if (mailbox.messages.length === 1) {
      const envelope = mailbox.messages[0];
      if (envelope.seq !== cursor + 1) fail("out-of-order");
      if (signal?.aborted) abortNow();
      const onAbort = () => {
        try {
          pairing?.close?.("aborted");
        } catch {
        }
      };
      signal?.addEventListener("abort", onAbort, {once: true});
      let view;
      try {
        view = await pairing.acceptOffer(envelope);
      } catch (error) {
        if (signal?.aborted) abortNow();
        throw error;
      } finally {
        signal?.removeEventListener("abort", onAbort);
      }
      if (signal?.aborted) abortNow();
      return {envelope, view, cursor: envelope.seq};
    }
    await delay(pollDelay, signal);
  }
  fail("poll-limit");
}
