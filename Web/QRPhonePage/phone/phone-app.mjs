import {createMeasurementRegistry, createPhoneMeasurement, MEASUREMENT_LIMITS} from "./vendor/measurement-transfer.mjs";
import {createPhoneSession, pairIsDirect, waitForOffer} from "./vendor/secure-link.mjs";
import {createBrowserCaptureAdapter} from "./capture-adapter.mjs";

const CAPTURE_DURATION_MS = 5500;
const state = {
  phase: "starting",
  error: null,
  closed: false,
  directPair: false,
  fragmentCleared: false,
  secureContext: false,
  sampleRate: 0,
  captureState: "idle",
  captureCleanup: null,
  events: [],
  messageQueue: Promise.resolve()
};
const abortController = new AbortController();
const registry = createMeasurementRegistry();
const ackWaiters = new Map();
let doneResolve = null;
let doneReject = null;
const donePromise = new Promise((resolve, reject) => {
  doneResolve = resolve;
  doneReject = reject;
});
donePromise.catch(() => {});
let appOptions = {};
let session = null;
let pc = null;
let channel = null;
let capture = null;
let phoneMeasurement = null;
let requestedSampleRate = 0;
let channelResolve = null;
const channelPromise = new Promise(resolve => {
  channelResolve = resolve;
});
let readyResolve = null;
const readyPromise = new Promise(resolve => {
  readyResolve = resolve;
});

function note(message) {
  appOptions.onStatus?.(String(message));
}

function pushEvent(name) {
  if (state.events.length >= 64) state.events.shift();
  const label = String(name);
  const wallAt = Date.now();
  state.events.push({at: performance.now(), wallAt, name: label});
  appOptions.onEvent?.({name: label, wallAt});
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

function sendJSON(target, object) {
  if (!target || target.readyState !== "open") return false;
  target.send(JSON.stringify(object));
  return true;
}

function pairingLive() {
  return !state.closed &&
    !abortController.signal.aborted &&
    session !== null &&
    session.pairing.closed !== true &&
    session.pairing.expiresAt > Date.now();
}

function assertSessionLive() {
  if (state.closed ||
      !pairingLive() ||
      !channel ||
      channel.readyState !== "open" ||
      !phoneMeasurement ||
      Date.now() >= phoneMeasurement.expiresAt) {
    throw new Error("pairing-expired");
  }
}

function fail(code) {
  if (state.closed) return;
  state.error = String(code || "error").slice(0, 64);
  pushEvent("failure:" + state.error);
  note(state.error);
  closeAll(state.error);
}

function closeAll(reason) {
  if (state.closed) return;
  state.closed = true;
  state.phase = "closed";
  if (reason && reason !== "completed") state.error = String(reason).slice(0, 64);
  abortController.abort();
  const closingCapture = capture;
  try {
    state.captureState = closingCapture?.state || state.captureState;
    state.captureCleanup = closingCapture?.cleanup || state.captureCleanup;
    closingCapture?.close();
  } catch {
  }
  capture = null;
  closingCapture?.whenCleaned?.().then(() => {
    state.captureCleanup = closingCapture.cleanup;
  }).catch(() => {});
  try {
    phoneMeasurement?.close();
  } catch {
  }
  try {
    session?.pairing?.close(reason || "closed");
  } catch {
  }
  try {
    session?.relay?.stop();
  } catch {
  }
  phoneMeasurement = null;
  session = null;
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
  if (doneReject) doneReject(new Error(reason || "closed"));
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

function waitForChannelEvent(timeoutMs, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(abortError());
      return;
    }
    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("channel-event-timeout"));
    }, timeoutMs);
    function cleanup() {
      clearTimeout(timer);
      signal?.removeEventListener("abort", aborted);
    }
    function aborted() {
      cleanup();
      reject(abortError());
    }
    signal?.addEventListener("abort", aborted, {once: true});
    channelPromise.then(value => {
      cleanup();
      resolve(value);
    }, error => {
      cleanup();
      reject(error);
    });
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

async function selectedPair(target, includeAddresses = false) {
  try {
    const stats = await target.getStats();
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
      selected.localSdpCandidates = sdpCandidates(target.localDescription);
      selected.remoteSdpCandidates = sdpCandidates(target.remoteDescription);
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

async function confirmedDirectPair(timeoutMs = 2000) {
  const deadline = Date.now() + timeoutMs;
  let stats = await selectedPair(pc);
  while (!pairIsDirect(stats)) {
    if (abortController.signal.aborted) throw abortError();
    if (Date.now() >= deadline) break;
    await delay(50, abortController.signal);
    stats = await selectedPair(pc);
  }
  return stats;
}

function waitForAck(sequence, deadline) {
  return new Promise((resolve, reject) => {
    if (deadline <= Date.now()) {
      reject(new Error("expired"));
      return;
    }
    const remaining = Math.max(1, Math.min(15000, deadline - Date.now()));
    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("ack-timeout"));
    }, remaining);
    function cleanup() {
      clearTimeout(timer);
      abortController.signal.removeEventListener("abort", onAbort);
      ackWaiters.delete(sequence);
    }
    function onAbort() {
      cleanup();
      reject(abortError());
    }
    abortController.signal.addEventListener("abort", onAbort, {once: true});
    ackWaiters.set(sequence, {
      resolve: () => {
        cleanup();
        resolve();
      },
      reject: error => {
        cleanup();
        reject(error);
      }
    });
  });
}

function waitForDone(deadline) {
  return new Promise((resolve, reject) => {
    if (deadline <= Date.now()) {
      reject(new Error("expired"));
      return;
    }
    let timer = setTimeout(() => {
      cleanup();
      reject(new Error("done-timeout"));
    }, Math.max(1, Math.min(15000, deadline - Date.now())));
    function cleanup() {
      clearTimeout(timer);
    }
    donePromise.then(value => {
      cleanup();
      resolve(value);
    }, error => {
      cleanup();
      reject(error);
    });
  });
}

async function waitForBufferedAmountLow(deadline) {
  if (channel.bufferedAmount <= 65536) return;
  return new Promise((resolve, reject) => {
    if (abortController.signal.aborted || channel.readyState !== "open") {
      reject(abortError());
      return;
    }
    const remaining = Number.isFinite(deadline) ? deadline - Date.now() : 5000;
    if (remaining <= 0) {
      reject(new Error("expired"));
      return;
    }
    let timer;
    function cleanup() {
      clearTimeout(timer);
      channel.removeEventListener("bufferedamountlow", onLow);
      abortController.signal.removeEventListener("abort", onAbort);
    }
    function onLow() {
      cleanup();
      resolve();
    }
    function onAbort() {
      cleanup();
      reject(abortError());
    }
    timer = setTimeout(() => {
      cleanup();
      reject(new Error("expired"));
    }, Math.max(1, Math.min(remaining, 15000)));
    channel.addEventListener("bufferedamountlow", onLow, {once: true});
    abortController.signal.addEventListener("abort", onAbort, {once: true});
  });
}

async function sendWav() {
  if (!capture) throw new Error("capture-missing");
  await delay(CAPTURE_DURATION_MS, abortController.signal);
  assertSessionLive();
  if (capture.state !== "recording") throw new Error("capture-stopped");
  const captured = capture.finish();
  if (captured.sampleRate !== phoneMeasurement.sampleRate) throw new Error("unsupported-sample-rate");
  await phoneMeasurement.loadPcm(captured.pcm);
  const deadline = Math.min(session.pairing.expiresAt, phoneMeasurement.expiresAt);
  while (true) {
    assertSessionLive();
    await waitForBufferedAmountLow(deadline);
    assertSessionLive();
    const reserved = phoneMeasurement.nextFrame();
    if (!reserved) break;
    const acknowledged = waitForAck(reserved.sequence, deadline);
    channel.send(reserved.frame);
    await acknowledged;
  }
  assertSessionLive();
  const complete = phoneMeasurement.buildComplete();
  if (!sendJSON(channel, {type: "stage3b2-control", action: "complete", complete})) {
    throw new Error("channel-closed");
  }
  pushEvent("complete-sent");
  await waitForDone(deadline);
  state.phase = "completed";
  closeAll("completed");
}

async function handleMessage(event) {
  if (typeof event.data === "string") {
    let message;
    try {
      message = JSON.parse(event.data);
    } catch {
      throw new Error("invalid-json");
    }
    if (!message || typeof message !== "object" || Array.isArray(message)) {
      throw new Error("invalid-message");
    }
    if (message.type === "stage3b2-control" && message.action === "grant") {
      if (!channel || channel.readyState !== "open" || phoneMeasurement) throw new Error("unexpected-grant");
      if (!capture || capture.state !== "ready") throw new Error("capture-not-ready");
      const fresh = await confirmedDirectPair();
      if (!pairIsDirect(fresh) || !pairingLive() || channel.readyState !== "open") {
        throw new Error("grant-without-pair");
      }
      if (capture.sampleRate !== message.sampleRate) throw new Error("unsupported-sample-rate");
      const measurement = createPhoneMeasurement({
        measurementId: message.measurementId,
        sampleRate: capture.sampleRate,
        grant: message.grant,
        authorization: {
          approved: true,
          directPair: true,
          pairingLive: pairingLive(),
          channelOpen: true
        },
        registry,
        ttlMs: MEASUREMENT_LIMITS.ttlMs
      });
      phoneMeasurement = measurement;
      const ready = measurement.confirmReady({active: true, sampleRate: capture.sampleRate});
      if (!sendJSON(channel, {type: "stage3b2-control", action: "ready", ready})) {
        throw new Error("channel-closed");
      }
      pushEvent("ready-sent");
      return;
    }
    if (message.type === "stage3b2-control" && message.action === "sweep") {
      if (!phoneMeasurement) throw new Error("unexpected-sweep");
      if (!capture || capture.state !== "ready") throw new Error("capture-not-ready");
      if (!pairingLive() || Date.now() >= phoneMeasurement.expiresAt) throw new Error("pairing-expired");
      pushEvent("sweep-received");
      phoneMeasurement.startFromSweep(message.sweep);
      state.phase = "recording";
      await capture.startRecording();
      if (!pairingLive() || channel.readyState !== "open") throw new Error("route-lost");
      pushEvent("recording-active");
      const recordingStarted = phoneMeasurement.recordingStartedMessage();
      if (!sendJSON(channel, {
        type: "stage3b2-control",
        action: "recording-started",
        recordingStarted
      })) {
        throw new Error("channel-closed");
      }
      appOptions.onRecordingStarted?.(recordingStarted.token);
      pushEvent("recording-started-sent");
      sendWav().catch(error => fail(error?.code || error?.message || "send-failed"));
      return;
    }
    if (message.type === "stage3b2-control" && message.action === "ack") {
      if (!phoneMeasurement) return;
      phoneMeasurement.acknowledge(message.ack);
      const waiter = ackWaiters.get(message.ack.sequence);
      if (waiter) waiter.resolve();
      pushEvent("ack");
      return;
    }
    if (message.type === "stage3b2-control" && message.action === "done") {
      if (message.measurementId !== phoneMeasurement?.measurementId) {
        throw new Error("unexpected-done");
      }
      doneResolve();
      return;
    }
    if (message.type === "stage3b2-control" && message.action === "error") {
      throw new Error(message.code || "peer-error");
    }
    throw new Error("unexpected-message");
  }
  throw new Error("unexpected-binary");
}

function setupChannel(channelValue) {
  channel = channelValue;
  channel.binaryType = "arraybuffer";
  channel.bufferedAmountLowThreshold = 16384;
  channel.onopen = () => {
    if (state.closed) return;
    pushEvent("channel-open");
    confirmedDirectPair().then(stats => {
      if (state.closed || !pairIsDirect(stats) || !pairingLive() || channel.readyState !== "open") {
        throw new Error("pair-not-direct");
      }
      state.directPair = true;
      state.fragmentCleared = session.fragmentCleared;
      sendJSON(channel, {
        type: "phone-open",
        stats,
        ua: navigator.userAgent,
        secureContext: window.isSecureContext,
        fragmentCleared: session.fragmentCleared
      });
      pushEvent("phone-open-sent");
      readyResolve();
      appOptions.onReady?.();
    }).catch(error => fail(error?.message || "phone-open-failed"));
  };
  channel.onmessage = event => {
    state.messageQueue = state.messageQueue.then(() => handleMessage(event)).catch(error => {
      fail(error?.code || error?.message || "message-failed");
    });
  };
  channel.onclose = () => {
    if (state.phase !== "completed" && !state.closed) fail("channel-closed");
  };
  channelResolve(channel);
}

async function startCapture() {
  if (state.closed) throw new Error("closed");
  if (!state.directPair || !channel || channel.readyState !== "open") throw new Error("channel-not-open");
  if (capture) return capture.ready;
  const adapter = createBrowserCaptureAdapter({
    windowRef: window,
    workletUrl: new URL("./capture-input-worklet.js", import.meta.url).href,
    processorName: "stage3c3-input",
    sourceMode: "input",
    session: {
      snapshot: () => ({
        macApproved: true,
        directPair: state.directPair,
        pairingLive: pairingLive(),
        channelOpen: Boolean(channel && channel.readyState === "open")
      })
    },
    requestStream: async ({audioContext}) => {
      if (typeof appOptions.requestStream !== "function") throw new Error("permission-provider-required");
      return appOptions.requestStream({audioContext, sampleRate: requestedSampleRate});
    },
    userActivation: appOptions.userActivation || window.navigator.userActivation,
    audioContextOptions: appOptions.audioContextOptions || {
      sampleRate: requestedSampleRate,
      latencyHint: "interactive"
    },
    expiryMs: Math.max(5000, Math.min(120000, session.pairing.expiresAt - Date.now())),
    limits: {maxDurationMs: 7000}
  });
  capture = adapter;
  try {
    const ready = await adapter.begin();
    if (adapter.sampleRate !== requestedSampleRate) {
      throw new Error("unsupported-sample-rate");
    }
    state.sampleRate = adapter.sampleRate;
    state.captureState = adapter.state;
    if (!sendJSON(channel, {type: "phone-ready", sampleRate: adapter.sampleRate})) {
      throw new Error("channel-closed");
    }
    pushEvent("phone-ready-sent");
    note("Microphone ready");
    return ready;
  } catch (error) {
    try {
      state.captureState = adapter.state;
      adapter.close();
      await adapter.whenCleaned();
      state.captureCleanup = adapter.cleanup;
    } catch {
    }
    capture = null;
    throw error;
  }
}

function cancel() {
  closeAll("cancelled");
}

function close() {
  closeAll("closed");
}

async function run() {
  const pageUrl = appOptions.pageUrl || window.location.origin + "/stage3a/peer.html";
  const pageOrigin = new URL(pageUrl).origin;
  const relayOrigin = appOptions.relayOrigin || window.location.origin;
  const link = appOptions.link || window.location.href;
  session = await createPhoneSession({
    config: {
      pageUrl,
      pageOrigin,
      relayOrigin
    },
    link,
    locationLike: appOptions.locationLike,
    historyLike: appOptions.historyLike,
    signal: abortController.signal
  });
  requestedSampleRate = session.parsed.sampleRate;
  state.fragmentCleared = session.fragmentCleared;
  state.secureContext = window.isSecureContext === true;
  if (!MEASUREMENT_LIMITS.sampleRates.includes(requestedSampleRate)) {
    throw new Error("unsupported-sample-rate");
  }
  pushEvent("phone-session");
  const offer = await waitForOffer(session.relay, session.pairing, {
    after: 0,
    maxPolls: 200,
    signal: abortController.signal
  });
  pushEvent("offer-authenticated");
  pc = new RTCPeerConnection({iceServers: []});
  pc.ondatachannel = event => setupChannel(event.channel);
  pc.onconnectionstatechange = () => {
    if (state.phase === "completed" || state.closed) return;
    if (["failed", "closed"].includes(pc.connectionState)) fail("path-lost");
  };
  pc.oniceconnectionstatechange = () => {
    if (state.phase === "completed" || state.closed) return;
    if (["failed", "closed"].includes(pc.iceConnectionState)) fail("path-lost");
  };
  await pc.setRemoteDescription({type: "offer", sdp: offer.view.sdp});
  const answer = await pc.createAnswer();
  await pc.setLocalDescription(answer);
  await waitForGathering(pc, 15000, abortController.signal);
  if (!pc.localDescription || typeof pc.localDescription.sdp !== "string") {
    throw new Error("missing-local-description");
  }
  const answerEnvelope = await session.pairing.sealAnswer(pc.localDescription.sdp);
  await session.relay.send(answerEnvelope);
  pushEvent("answer-sent");
  const opened = await waitForChannelEvent(15000, abortController.signal);
  await waitForChannel(opened, 30000, abortController.signal);
  await readyPromise;
  note("Measurement channel ready");
  return {
    startCapture,
    cancel,
    close,
    inspectSelectedPair: () => selectedPair(pc, true),
    snapshot: () => ({
      phase: state.phase,
      error: state.error,
      closed: state.closed,
      directPair: state.directPair,
      fragmentCleared: state.fragmentCleared,
      secureContext: state.secureContext,
      sampleRate: state.sampleRate,
      captureState: capture?.state || state.captureState,
      captureCleanup: capture?.cleanup || state.captureCleanup
    })
  };
}

export async function startPhoneApp(options = {}) {
  appOptions = options;
  try {
    return await run();
  } catch (error) {
    fail(error?.code || error?.message || "phone-failed");
    throw error;
  }
}
