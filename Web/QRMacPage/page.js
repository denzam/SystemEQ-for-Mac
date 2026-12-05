const nativeHandler = window.webkit?.messageHandlers?.systemeqQR || null;
const statusNode = document.getElementById("status");
const panelNode = document.getElementById("qr-panel");
const pageState = {
  phase: "starting",
  error: null,
  shutdown: false,
  resultSent: false,
  phoneOpen: false,
  phoneReadyReported: false,
  phoneReadyControl: false,
  nativeSweepAuthorized: false,
  sweepToken: null,
  sweepSent: false,
  recordingStartedReported: false,
  channelOpen: false,
  events: [],
  bootstrap: null,
  messageQueue: Promise.resolve()
};
let bootstrap = null;
let pairing = null;
let relay = null;
let pc = null;
let channel = null;
let macMeasurement = null;
let measurementRegistry = null;
let expiryTimer = null;
const abortController = new AbortController();

window.__systemeqQRPage = {
  get phase() {
    return pageState.phase;
  },
  get error() {
    return pageState.error;
  },
  get resultSent() {
    return pageState.resultSent;
  },
  get events() {
    return pageState.events.slice();
  },
  inspectSelectedPair: function() {
    return selectedPair(true);
  }
};

window.__systemeqQRBridge = {
  sweepAuthorized: function(token) {
    if (pageState.shutdown) return;
    if (!isToken(token, 22)) {
      failPage(pageFailure("invalid-sweep-token"));
      return;
    }
    pageState.nativeSweepAuthorized = true;
    pageState.sweepToken = token;
    sendSweepIfReady();
  }
};

function pushEvent(name) {
  if (pageState.events.length >= 64) pageState.events.shift();
  pageState.events.push({at: performance.now(), name: String(name)});
}

function setStatus(text) {
  if (statusNode) statusNode.textContent = String(text);
}

function markErrorState() {
  if (panelNode) panelNode.dataset.state = "error";
}

function postNative(message) {
  if (!nativeHandler) return;
  try {
    nativeHandler.postMessage(message);
  } catch {
  }
}

function safeCode(value) {
  const text = String(value || "error")
    .toLowerCase()
    .replace(/[^a-z0-9-]/g, "-")
    .slice(0, 64);
  return text || "error";
}

function pageFailure(code) {
  const error = new Error(code);
  error.code = safeCode(code);
  return error;
}

function isPlainObject(value) {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function isToken(value, length) {
  return typeof value === "string" && new RegExp("^[A-Za-z0-9_-]{" + length + "}$").test(value);
}

function canonicalOrigin(value) {
  if (typeof value !== "string" || value.length > 256) return null;
  let url;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  if (url.protocol !== "https:" || !url.hostname) return null;
  if (url.username || url.password || url.search || url.hash) return null;
  if (url.pathname !== "/") return null;
  return url.origin;
}

function validPhonePageURL(value) {
  if (typeof value !== "string" || value.length > 512) return false;
  let url;
  try {
    url = new URL(value);
  } catch {
    return false;
  }
  if (url.protocol !== "https:" || !url.hostname) return false;
  if (url.username || url.password || url.search || url.hash) return false;
  return url.pathname !== "/" && !url.pathname.endsWith("/");
}

function validBootstrap(value) {
  if (!isPlainObject(value)) return false;
  const keys = Object.keys(value).sort().join(",");
  if (keys !== "expiresAt,generation,macBearer,measurementId,pairingId,phoneBearer,phonePageURL,relayOrigin,relaySessionId,sampleRate,userApproved,version") {
    return false;
  }
  const now = Date.now();
  if (value.version !== 1) return false;
  if (!isToken(value.pairingId, 22) || !isToken(value.measurementId, 22)) return false;
  if (!Number.isSafeInteger(value.generation) || value.generation <= 0) return false;
  if (!Number.isSafeInteger(value.expiresAt) || value.expiresAt <= now) return false;
  if (value.expiresAt - now > 600000 + 1000) return false;
  if (value.sampleRate !== 44100 && value.sampleRate !== 48000) return false;
  if (canonicalOrigin(value.relayOrigin) !== value.relayOrigin) return false;
  if (!isToken(value.relaySessionId, 22)) return false;
  if (!isToken(value.macBearer, 43) || !isToken(value.phoneBearer, 43)) return false;
  if (!validPhonePageURL(value.phonePageURL)) return false;
  if (value.userApproved !== true) return false;
  return true;
}

function pairingLive() {
  return !pageState.shutdown &&
    !abortController.signal.aborted &&
    Boolean(pairing) &&
    pairing.closed !== true &&
    pairing.expiresAt > Date.now();
}

function channelOpen() {
  return Boolean(channel) && channel.readyState === "open";
}

function sendJSON(target, object) {
  if (!target || target.readyState !== "open") return false;
  target.send(JSON.stringify(object));
  return true;
}

function abortError() {
  return new DOMException("Aborted", "AbortError");
}

function withTimeout(promise, milliseconds, code) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(pageFailure(code)), milliseconds);
    promise.then(
      value => {
        clearTimeout(timer);
        resolve(value);
      },
      error => {
        clearTimeout(timer);
        reject(error);
      }
    );
  });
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

function waitForGathering(target, timeoutMs, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(abortError());
      return;
    }
    if (target.iceGatheringState === "complete") {
      resolve();
      return;
    }
    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("ice-gathering-timeout"));
    }, timeoutMs);
    function cleanup() {
      clearTimeout(timer);
      target.removeEventListener("icegatheringstatechange", check);
      signal?.removeEventListener("abort", aborted);
    }
    function check() {
      if (target.iceGatheringState === "complete") {
        cleanup();
        resolve();
      }
    }
    function aborted() {
      cleanup();
      reject(abortError());
    }
    target.addEventListener("icegatheringstatechange", check);
    signal?.addEventListener("abort", aborted, {once: true});
  });
}

function waitForChannel(target, timeoutMs, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(abortError());
      return;
    }
    if (target.readyState === "open") {
      resolve();
      return;
    }
    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("channel-open-timeout"));
    }, timeoutMs);
    function cleanup() {
      clearTimeout(timer);
      target.removeEventListener("open", opened);
      signal?.removeEventListener("abort", aborted);
    }
    function opened() {
      cleanup();
      resolve();
    }
    function aborted() {
      cleanup();
      reject(abortError());
    }
    target.addEventListener("open", opened);
    signal?.addEventListener("abort", aborted, {once: true});
  });
}

function waitForEnvelope(client, type, after, maxPolls, signal, pollIntervalMs = 100) {
  return (async () => {
    let cursor = after;
    for (let poll = 0; poll < maxPolls; poll += 1) {
      if (signal?.aborted) throw abortError();
      const mailbox = await client.read(cursor);
      if (signal?.aborted) throw abortError();
      if (mailbox.messages.length > 1) throw pageFailure("unexpected-batch");
      if (mailbox.messages.length === 1) {
        const envelope = mailbox.messages[0];
        if (envelope.seq !== cursor + 1) throw pageFailure("out-of-order");
        if (envelope.type !== type) throw pageFailure("unexpected-envelope");
        return envelope;
      }
      const interval = typeof pollIntervalMs === "function" ? pollIntervalMs(poll) : pollIntervalMs;
      await delay(interval, signal);
    }
    throw pageFailure("poll-limit");
  })();
}

function sdpCandidates(description) {
  if (!description || typeof description.sdp !== "string") return [];
  return description.sdp
    .split(/\r?\n/)
    .filter(line => line.startsWith("a=candidate:"))
    .slice(0, 32)
    .map(line => {
      const fields = line.slice("a=candidate:".length).trim().split(/\s+/);
      if (fields.length < 8) return null;
      return {
        foundation: fields[0],
        component: fields[1],
        protocol: fields[2],
        priority: fields[3],
        address: fields[4],
        port: Number(fields[5]),
        type: fields[7],
        relatedAddress: fields[8] === "raddr" ? fields[9] : null,
        relatedPort: fields[10] === "rport" ? Number(fields[11]) : null
      };
    })
    .filter(candidate => candidate !== null);
}

async function selectedPair(includeAddresses = false) {
  try {
    const stats = await pc.getStats();
    const localCandidates = new Map();
    const remoteCandidates = new Map();
    const pairs = [];
    const transports = [];
    stats.forEach(report => {
      if (report.type === "local-candidate") localCandidates.set(report.id, report);
      if (report.type === "remote-candidate") remoteCandidates.set(report.id, report);
      if (report.type === "candidate-pair") pairs.push(report);
      if (report.type === "transport") transports.push(report);
    });
    let relayCandidates = 0;
    localCandidates.forEach(candidate => {
      if (candidate.candidateType === "relay") relayCandidates += 1;
    });
    remoteCandidates.forEach(candidate => {
      if (candidate.candidateType === "relay") relayCandidates += 1;
    });
    const selectedTransports = transports.filter(transport => typeof transport.selectedCandidatePairId === "string" && transport.selectedCandidatePairId);
    const selection = {
      source: "transport-selected-id",
      transportCount: transports.length,
      selectedTransportCount: selectedTransports.length
    };
    if (selectedTransports.length !== 1) {
      return {pair: null, relayCandidates, selection: {...selection, source: "no-unambiguous-transport"}};
    }
    const transport = selectedTransports[0];
    if (transport.dtlsState !== "connected") {
      return {pair: null, relayCandidates, selection: {...selection, source: "transport-not-confirmed", dtlsState: transport.dtlsState || null}};
    }
    const pair = pairs.find(item => item.id === transport.selectedCandidatePairId);
    if (!pair) {
      return {pair: null, relayCandidates, selection: {...selection, source: "missing-selected-pair"}};
    }
    const local = localCandidates.get(pair.localCandidateId) || {};
    const remote = remoteCandidates.get(pair.remoteCandidateId) || {};
    const selected = {
      id: pair.id,
      state: pair.state || null,
      nominated: pair.nominated === true,
      protocol: local.protocol || null,
      localType: local.candidateType || null,
      remoteType: remote.candidateType || null
    };
    if (includeAddresses) {
      selected.localPort = local.port || null;
      selected.remotePort = remote.port || null;
      selected.localFoundation = local.foundation || null;
      selected.remoteFoundation = remote.foundation || null;
      selected.localCandidateId = pair.localCandidateId || null;
      selected.remoteCandidateId = pair.remoteCandidateId || null;
      selected.localAddress = typeof local.address === "string" ? local.address : null;
      selected.remoteAddress = typeof remote.address === "string" ? remote.address : null;
      selected.localRelatedAddress = typeof local.relatedAddress === "string" ? local.relatedAddress : null;
      selected.remoteRelatedAddress = typeof remote.relatedAddress === "string" ? remote.relatedAddress : null;
      selected.localUrl = typeof local.url === "string" ? local.url : null;
      selected.remoteUrl = typeof remote.url === "string" ? remote.url : null;
      selected.localPriority = typeof local.priority === "number" ? local.priority : null;
      selected.remotePriority = typeof remote.priority === "number" ? remote.priority : null;
      selected.localSdpCandidates = sdpCandidates(pc.localDescription);
      selected.remoteSdpCandidates = sdpCandidates(pc.remoteDescription);
    }
    return {
      pair: selected,
      relayCandidates,
      selection: {
        ...selection,
        dtlsState: transport.dtlsState,
        selectedCandidatePairId: transport.selectedCandidatePairId
      }
    };
  } catch (error) {
    return {error: String(error), relayCandidates: -1, selection: {source: "stats-error"}};
  }
}

async function confirmedDirectPair(signal, timeoutMs = 2000) {
  const deadline = Date.now() + timeoutMs;
  let stats = await selectedPair();
  while (!pairIsDirect(stats)) {
    if (signal?.aborted) throw abortError();
    if (Date.now() >= deadline) break;
    await delay(50, signal);
    stats = await selectedPair();
  }
  if (signal?.aborted) throw abortError();
  return stats;
}

async function reportTransport() {
  const stats = await confirmedDirectPair(abortController.signal);
  if (!pairIsDirect(stats)) throw pageFailure("pair-not-direct");
  if (!pairingLive() || !channelOpen() || pageState.shutdown) throw pageFailure("transport-closed");
  postNative({
    type: "transport-ready",
    measurementId: bootstrap.measurementId,
    generation: bootstrap.generation,
    pair: stats.pair,
    selection: stats.selection,
    relayCandidates: stats.relayCandidates
  });
  pushEvent("transport-ready");
  return stats;
}

function sendSweepIfReady() {
  if (pageState.shutdown || !pageState.nativeSweepAuthorized || !pageState.phoneReadyControl) return;
  if (pageState.sweepSent || !macMeasurement || macMeasurement.state !== "ready") return;
  if (!isToken(pageState.sweepToken, 22) || !pairingLive() || !channelOpen()) {
    failPage(pageFailure("sweep-without-transport"));
    return;
  }
  try {
    const sweep = macMeasurement.permitSweep(pageState.sweepToken);
    pageState.sweepToken = null;
    if (!sendJSON(channel, {type: "stage3b2-control", action: "sweep", sweep})) {
      throw pageFailure("channel-closed");
    }
    pageState.sweepSent = true;
    setStatus("Measuring...");
    pushEvent("sweep-sent");
  } catch (error) {
    failPage(error);
  }
}

async function requestMeasurementGrant() {
  if (!pageState.phoneOpen || pageState.shutdown || macMeasurement) {
    throw pageFailure("unexpected-phone-ready");
  }
  const fresh = await confirmedDirectPair(abortController.signal);
  if (!pairIsDirect(fresh) || !pairingLive() || !channelOpen()) {
    throw pageFailure("phone-ready-without-pair");
  }
  const ttlMs = Math.min(MEASUREMENT_LIMITS.ttlMs, Math.floor(pairing.expiresAt - Date.now()) - 1000);
  if (ttlMs <= 0) throw pageFailure("expired");
  const measurement = createMacMeasurement({
    measurementId: bootstrap.measurementId,
    sampleRate: bootstrap.sampleRate,
    authorization: {
      approved: true,
      directPair: true,
      pairingLive: pairingLive(),
      channelOpen: true
    },
    registry: measurementRegistry,
    ttlMs
  });
  if (measurement.expiresAt > pairing.expiresAt) {
    measurement.close();
    throw pageFailure("grant-exceeds-pairing");
  }
  macMeasurement = measurement;
  const grant = measurement.grantMessage();
  if (!sendJSON(channel, {
    type: "stage3b2-control",
    action: "grant",
    measurementId: bootstrap.measurementId,
    sampleRate: bootstrap.sampleRate,
    grant
  })) {
    throw pageFailure("channel-closed");
  }
  setStatus("Phone preparing...");
  pushEvent("grant-sent");
}

async function handleReadyControl(message) {
  if (!macMeasurement || pageState.phoneReadyControl || pageState.shutdown) {
    throw pageFailure("unexpected-ready");
  }
  macMeasurement.acceptReady(message.ready);
  const fresh = await confirmedDirectPair(abortController.signal);
  if (!pairIsDirect(fresh) || !pairingLive() || !channelOpen()) {
    throw pageFailure("ready-without-pair");
  }
  pageState.phoneReadyControl = true;
  pageState.phoneReadyReported = true;
  postNative({
    type: "phone-ready",
    measurementId: bootstrap.measurementId,
    sampleRate: bootstrap.sampleRate
  });
  setStatus("Waiting for measurement authorization...");
  pushEvent("phone-ready-reported");
  sendSweepIfReady();
}

async function handleRecordingStarted(message) {
  if (!macMeasurement ||
      !pageState.sweepSent ||
      pageState.recordingStartedReported ||
      pageState.shutdown) {
    throw pageFailure("unexpected-recording-started");
  }
  macMeasurement.acceptRecordingStarted(message.recordingStarted);
  const fresh = await confirmedDirectPair(abortController.signal);
  if (!pairIsDirect(fresh) || !pairingLive() || !channelOpen()) {
    throw pageFailure("recording-started-without-pair");
  }
  pageState.recordingStartedReported = true;
  try {
    window.webkit?.messageHandlers?.qrFixtureTimeline?.postMessage({
      name: "recording-started-token",
      wallAt: Date.now(),
      token: message.recordingStarted.token
    });
  } catch {
  }
  postNative({
    type: "recording-started",
    measurementId: bootstrap.measurementId,
    token: message.recordingStarted.token,
    exp: message.recordingStarted.exp,
    generation: bootstrap.generation
  });
  setStatus("Recording started");
  pushEvent("recording-started-reported");
}

async function handleComplete(message) {
  if (!macMeasurement || pageState.resultSent || pageState.shutdown) {
    throw pageFailure("unexpected-complete");
  }
  const result = await macMeasurement.finish(message.complete);
  if (pageState.shutdown) return;
  const fresh = await confirmedDirectPair(abortController.signal);
  if (!pairIsDirect(fresh) ||
      !pairingLive() ||
      !channelOpen() ||
      Date.now() >= macMeasurement.expiresAt) {
    throw pageFailure("finish-without-pair");
  }
  const payload = {
    type: "result",
    measurementId: bootstrap.measurementId,
    sampleRate: result.sampleRate,
    sha256: result.sha256,
    wavBase64: bytesToBase64(result.wav)
  };
  pageState.resultSent = true;
  pageState.phase = "completed";
  postNative(payload);
  sendJSON(channel, {
    type: "stage3b2-control",
    action: "done",
    measurementId: bootstrap.measurementId
  });
  setStatus("Measurement sent");
  pushEvent("result-posted");
  shutdown("completed", "completed");
}

function bytesToBase64(bytes) {
  let binary = "";
  const chunk = 0x1000;
  for (let offset = 0; offset < bytes.length; offset += chunk) {
    binary += String.fromCharCode(...bytes.subarray(offset, Math.min(offset + chunk, bytes.length)));
  }
  return btoa(binary);
}

async function handleControl(message) {
  if (!isPlainObject(message) || typeof message.type !== "string") {
    throw pageFailure("invalid-message");
  }
  if (message.type === "stage3b2-control") {
    if (message.action === "ready") {
      await handleReadyControl(message);
      return;
    }
    if (message.action === "recording-started") {
      await handleRecordingStarted(message);
      return;
    }
    if (message.action === "complete") {
      await handleComplete(message);
      return;
    }
    if (message.action === "error") {
      throw pageFailure(message.code || "peer-error");
    }
    throw pageFailure("unexpected-control");
  }
  if (message.type === "phone-open") {
    if (pageState.phoneOpen || pageState.shutdown) throw pageFailure("duplicate-phone-open");
    if (!pairIsDirect(message.stats)) throw pageFailure("phone-not-direct");
    pageState.phoneOpen = true;
    setStatus("Phone connected");
    pushEvent("phone-open");
    return;
  }
  if (message.type === "phone-ready") {
    await requestMeasurementGrant();
    return;
  }
  throw pageFailure("unexpected-message");
}

async function handleBinary(data) {
  if (pageState.shutdown || pageState.resultSent) return;
  if (!macMeasurement || !pairingLive() || !channelOpen()) {
    throw pageFailure("unexpected-block");
  }
  const bytes = data instanceof ArrayBuffer
    ? new Uint8Array(data)
    : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
  const ack = macMeasurement.acceptBlock(bytes);
  if (!sendJSON(channel, {type: "stage3b2-control", action: "ack", ack})) {
    throw pageFailure("channel-closed");
  }
  pushEvent("block-ack");
}

function handleChannelData(data) {
  pageState.messageQueue = pageState.messageQueue.then(async () => {
    if (pageState.shutdown) return;
    if (typeof data === "string") {
      let message;
      try {
        message = JSON.parse(data);
      } catch {
        throw pageFailure("invalid-json");
      }
      await handleControl(message);
      return;
    }
    await handleBinary(data);
  }).catch(error => {
    failPage(error);
  });
}

function failPage(error) {
  if (pageState.shutdown) return;
  const code = safeCode(error?.code || error?.message || "error");
  pageState.error = code;
  markErrorState();
  setStatus("Measurement could not continue (" + code + ").");
  pushEvent("failure:" + code);
  if (pageState.resultSent) {
    shutdown("completed", code);
    return;
  }
  const mode = pageState.phoneReadyReported ? "transport-lost" : "page-error";
  shutdown(mode, code);
}

function shutdown(mode, code) {
  if (pageState.shutdown) return;
  pageState.shutdown = true;
  if (pageState.phase !== "completed") pageState.phase = "closed";
  if (code && code !== "completed") pageState.error = safeCode(code);
  clearTimeout(expiryTimer);
  expiryTimer = null;
  abortController.abort();
  if (mode !== "completed" && channelOpen()) {
    try {
      sendJSON(channel, {type: "stage3b2-control", action: "error", code: safeCode(code)});
    } catch {
    }
  }
  try {
    macMeasurement?.close();
  } catch {
  }
  try {
    pairing?.close(code || "closed");
  } catch {
  }
  try {
    relay?.stop();
  } catch {
  }
  macMeasurement = null;
  pairing = null;
  relay = null;
  if (channel) {
    channel.onopen = null;
    channel.onmessage = null;
    channel.onclose = null;
    try {
      channel.close();
    } catch {
    }
  }
  channel = null;
  if (pc) {
    pc.onconnectionstatechange = null;
    pc.oniceconnectionstatechange = null;
    try {
      pc.close();
    } catch {
    }
  }
  pc = null;
  if (mode === "close") {
    postNative({type: "close"});
  } else if (mode === "transport-lost") {
    postNative({type: "transport-lost"});
  } else if (mode === "page-error") {
    postNative({
      type: "page-error",
      code: safeCode(code),
      generation: bootstrap?.generation
    });
  }
}

function armExpiry() {
  clearTimeout(expiryTimer);
  const remaining = bootstrap.expiresAt - Date.now();
  if (remaining <= 0) {
    failPage(pageFailure("expired"));
    return;
  }
  expiryTimer = setTimeout(() => {
    if (pageState.resultSent || pageState.shutdown) return;
    failPage(pageFailure("expired"));
  }, Math.max(1, remaining));
}

async function resolveOfferMdnsCandidates(sdp) {
  const resolver = window.webkit?.messageHandlers?.systemeqQRResolve;
  if (!resolver || typeof resolver.postMessage !== "function" || typeof sdp !== "string") {
    return sdp;
  }
  const hosts = [];
  const seen = new Set();
  for (const line of sdp.split(/\r?\n/)) {
    if (!line.startsWith("a=candidate:")) continue;
    const address = line.slice("a=candidate:".length).trim().split(/\s+/)[4] || "";
    if (address.endsWith(".local") && !seen.has(address)) {
      seen.add(address);
      hosts.push(address);
      if (hosts.length >= 16) break;
    }
  }
  if (hosts.length === 0) return sdp;
  const resolved = await withTimeout(resolver.postMessage({hosts}), 2000, "resolve-timeout");
  if (!resolved || typeof resolved !== "object") return sdp;
  const out = [];
  for (const line of sdp.split(/\r?\n/)) {
    out.push(line);
    if (!line.startsWith("a=candidate:")) continue;
    const prefix = "a=candidate:";
    const fields = line.slice(prefix.length).trim().split(/\s+/);
    const address = fields[4] || "";
    const replacement = typeof resolved[address] === "string" ? resolved[address] : "";
    if (!replacement) continue;
    fields[4] = replacement;
    if (/^\d+$/.test(fields[3] || "")) {
      fields[3] = String(Math.max(1, Number(fields[3]) - 1));
    }
    out.push(prefix + fields.join(" "));
  }
  return out.join("\r\n");
}

async function run() {
  bootstrap = window.__systemeqQRBootstrap;
  if (!validBootstrap(bootstrap) || !nativeHandler) {
    shutdown("close", "invalid-bootstrap");
    return;
  }
  pageState.bootstrap = bootstrap;
  measurementRegistry = createMeasurementRegistry();
  postNative({
    type: "bridge-ready",
    pairingId: bootstrap.pairingId,
    measurementId: bootstrap.measurementId,
    generation: bootstrap.generation,
    expiresAt: bootstrap.expiresAt
  });
  pushEvent("bridge-ready");
  armExpiry();
  setStatus("Preparing a temporary pairing link...");

  const remaining = bootstrap.expiresAt - Date.now();
  if (remaining < 1000) throw pageFailure("expired");
  const invitation = await createInvitation({ttlMs: Math.min(remaining, 600000)});
  const linkExpiresAt = Math.min(invitation.expiresAt, bootstrap.expiresAt);
  const phonePage = new URL(bootstrap.phonePageURL);
  const trusted = validateConfig({
    pageUrl: bootstrap.phonePageURL,
    pageOrigin: phonePage.origin,
    relayOrigin: bootstrap.relayOrigin
  });
  const qrLink = encodeQrLink(trusted, {
    relaySessionId: bootstrap.relaySessionId,
    phoneBearer: bootstrap.phoneBearer,
    pairingQrPayload: invitation.qrPayload,
    expiresAt: linkExpiresAt,
    sampleRate: bootstrap.sampleRate
  });
  postNative({
    type: "pairing-ready",
    qrLink,
    expiresAt: linkExpiresAt,
    generation: bootstrap.generation
  });
  pushEvent("pairing-ready");
  setStatus("Waiting for the phone...");

  pairing = await SecurePairing.fromQR({role: ROLES.MAC, qrPayload: invitation.qrPayload});
  relay = createRelayClient({
    relayOrigin: bootstrap.relayOrigin,
    sessionId: bootstrap.relaySessionId,
    bearer: bootstrap.macBearer,
    role: ROLES.MAC,
    maxRequests: 1500,
    signal: abortController.signal
  });
  const mailbox = await withTimeout(relay.read(0), 15000, "relay-readiness-timeout");
  if (!mailbox || !Array.isArray(mailbox.messages) || mailbox.messages.length !== 0) {
    throw pageFailure("unexpected-mailbox");
  }
  pushEvent("relay-ready");
  pc = new RTCPeerConnection({iceServers: []});
  channel = pc.createDataChannel("stage3b2", {ordered: true});
  channel.binaryType = "arraybuffer";
  channel.bufferedAmountLowThreshold = 16384;
  channel.onopen = () => {
    if (pageState.shutdown) return;
    pageState.channelOpen = true;
    pushEvent("channel-open");
    reportTransport().catch(failPage);
  };
  channel.onmessage = event => {
    handleChannelData(event.data);
  };
  channel.onclose = () => {
    if (pageState.resultSent || pageState.shutdown) return;
    failPage(pageFailure("channel-closed"));
  };
  pc.onconnectionstatechange = () => {
    if (pageState.resultSent || pageState.shutdown) return;
    if (["failed", "closed"].includes(pc.connectionState)) {
      failPage(pageFailure("path-lost"));
    }
  };
  pc.oniceconnectionstatechange = () => {
    if (pageState.resultSent || pageState.shutdown) return;
    if (["failed", "closed"].includes(pc.iceConnectionState)) {
      failPage(pageFailure("path-lost"));
    }
  };

  const offer = await withTimeout(pc.createOffer(), 10000, "offer-timeout");
  pushEvent("offer-created");
  if (abortController.signal.aborted) throw abortError();
  await withTimeout(pc.setLocalDescription(offer), 10000, "local-description-timeout");
  pushEvent("local-description");
  if (abortController.signal.aborted) throw abortError();
  await withTimeout(waitForGathering(pc, 15000, abortController.signal), 16000, "ice-gathering-timeout");
  pushEvent("gathering-complete");
  if (!pc.localDescription || typeof pc.localDescription.sdp !== "string") {
    throw pageFailure("missing-local-description");
  }
  let offerSdp = pc.localDescription.sdp;
  try {
    offerSdp = await resolveOfferMdnsCandidates(offerSdp);
  } catch {
  }
  const offerEnvelope = await withTimeout(pairing.sealOffer(offerSdp), 15000, "seal-timeout");
  pushEvent("offer-sealed");
  if (abortController.signal.aborted) throw abortError();
  await withTimeout(relay.send(offerEnvelope), 15000, "relay-send-timeout");
  pushEvent("offer-sent");
  if (abortController.signal.aborted) throw abortError();
  const answerEnvelope = await waitForEnvelope(
    relay,
    "answer",
    0,
    1400,
    abortController.signal,
    poll => (poll < 10 ? 100 : 500)
  );
  const answerView = await withTimeout(pairing.acceptAnswer(answerEnvelope), 15000, "answer-auth-timeout");
  if (abortController.signal.aborted) throw abortError();
  await withTimeout(pc.setRemoteDescription({type: "answer", sdp: answerView.sdp}), 15000, "remote-description-timeout");
  pushEvent("remote-description");
  if (abortController.signal.aborted) throw abortError();
  await withTimeout(waitForChannel(channel, 30000, abortController.signal), 31000, "channel-timeout");
  pushEvent("channel-ready");
  if (abortController.signal.aborted) throw abortError();
  setStatus("Phone connected");
}

run().catch(error => {
  failPage(error);
});
