const fixture = window.__QR_FIXTURE__;
const statusNode = document.getElementById("status");
const state = {
  phase: "starting",
  error: null,
  closed: false,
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
let session = null;
let pc = null;
let channel = null;
let phoneMeasurement = null;
let channelResolve = null;
const channelPromise = new Promise(resolve => {
  channelResolve = resolve;
});

window.__qrFixture = {
  get phase() {
    return state.phase;
  },
  get error() {
    return state.error;
  },
  get events() {
    return state.events.slice();
  },
  inspectSelectedPair() {
    return selectedPair(pc, true);
  },
  abort() {
    closeAll("fixture-abort");
  }
};

function note(message) {
  if (statusNode) statusNode.textContent = String(message);
}

function pushEvent(name) {
  if (state.events.length >= 64) state.events.shift();
  const label = String(name);
  const wallAt = Date.now();
  state.events.push({at: performance.now(), wallAt, name: label});
  try {
    window.webkit?.messageHandlers?.qrPhoneFixture?.postMessage({name: label, wallAt});
  } catch {
  }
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

function generateSweep(sampleRate, amplitude = 0.55) {
  const total = Math.floor(3.89 * sampleRate);
  const samples = new Float32Array(total);
  let index = 0;
  const leadN = Math.floor(0.15 * sampleRate);
  index += leadN;
  const preambleN = Math.floor(0.06 * sampleRate);
  const preambleFadeN = Math.max(1, Math.floor(0.005 * sampleRate));
  for (let i = 0; i < preambleN; i++) {
    const env = Math.min(1, i / preambleFadeN, (preambleN - 1 - i) / preambleFadeN);
    samples[index + i] = amplitude * env * Math.sin(2 * Math.PI * 1000 * (i / sampleRate));
  }
  index += preambleN;
  index += Math.floor((0.08 + 0.35) * sampleRate);
  const sweepN = Math.floor(3.0 * sampleRate);
  const sweepFadeN = Math.max(1, Math.floor(0.02 * sampleRate));
  const k = Math.log(8000 / 40);
  for (let i = 0; i < sweepN; i++) {
    const t = i / sampleRate;
    const phase = 2 * Math.PI * 40 * 3.0 / k * (Math.exp(k * t / 3.0) - 1);
    const env = Math.min(1, i / sweepFadeN, (sweepN - 1 - i) / sweepFadeN);
    samples[index + i] = amplitude * env * Math.sin(phase);
  }
  index += sweepN;
  const pcm = new Int16Array(total);
  for (let i = 0; i < total; i++) {
    const value = Math.max(-1, Math.min(1, samples[i]));
    pcm[i] = Math.max(-32768, Math.min(32767, Math.round(value * 32767)));
  }
  return new Uint8Array(pcm.buffer);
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
  const sampleRate = phoneMeasurement.sampleRate;
  const pcm = generateSweep(sampleRate);
  const meta = await phoneMeasurement.loadPcm(pcm);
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
      const fresh = await confirmedDirectPair();
      if (!pairIsDirect(fresh) || !pairingLive() || channel.readyState !== "open") {
        throw new Error("grant-without-pair");
      }
      const measurement = createPhoneMeasurement({
        measurementId: message.measurementId,
        sampleRate: message.sampleRate,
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
      const ready = measurement.confirmReady({active: true, sampleRate: message.sampleRate});
      if (!sendJSON(channel, {type: "stage3b2-control", action: "ready", ready})) {
        throw new Error("channel-closed");
      }
      pushEvent("ready-sent");
      return;
    }
    if (message.type === "stage3b2-control" && message.action === "sweep") {
      if (!phoneMeasurement) throw new Error("unexpected-sweep");
      if (!pairingLive() || Date.now() >= phoneMeasurement.expiresAt) throw new Error("pairing-expired");
      pushEvent("sweep-received");
      if (fixture.abortOnSweep) {
        closeAll("fixture-transport-loss");
        return;
      }
      phoneMeasurement.startFromSweep(message.sweep);
      state.phase = "recording";
      pushEvent("recording-active");
      if (fixture.abortBeforeRecordingStart) {
        closeAll("fixture-transport-loss");
        return;
      }
      if (fixture.recordingDelayMs) {
        await delay(fixture.recordingDelayMs, abortController.signal);
      }
      if (fixture.omitRecordingStart) {
        return;
      }
      const recordingStarted = phoneMeasurement.recordingStartedMessage();
      if (fixture.recordingTokenOverride) {
        recordingStarted.token = fixture.recordingTokenOverride;
      }
      if (!sendJSON(channel, {
        type: "stage3b2-control",
        action: "recording-started",
        recordingStarted
      })) {
        throw new Error("channel-closed");
      }
      try {
        window.webkit?.messageHandlers?.qrPhoneFixture?.postMessage({
          name: "recording-token",
          wallAt: Date.now(),
          token: recordingStarted.token
        });
      } catch {
      }
      pushEvent("recording-started-sent");
      if (fixture.duplicateRecordingStart) {
        sendJSON(channel, {
          type: "stage3b2-control",
          action: "recording-started",
          recordingStarted
        });
      }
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
      sendJSON(channel, {
        type: "phone-open",
        stats,
        ua: navigator.userAgent,
        secureContext: isSecureContext,
        fragmentCleared: session.fragmentCleared
      });
      sendJSON(channel, {type: "phone-ready"});
      pushEvent("phone-ready-sent");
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

async function run() {
  if (!fixture || typeof fixture !== "object") throw new Error("missing-fixture");
  if (typeof fixture.link !== "string" || typeof fixture.relayOrigin !== "string") throw new Error("invalid-fixture");
  const phonePageURL = "https://phone.test/stage3a/peer.html";
  session = await createPhoneSession({
    config: {
      pageUrl: phonePageURL,
      pageOrigin: "https://phone.test",
      relayOrigin: fixture.relayOrigin
    },
    link: fixture.link,
    signal: abortController.signal
  });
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
    if (["failed", "disconnected", "closed"].includes(pc.connectionState)) fail("path-lost");
  };
  pc.oniceconnectionstatechange = () => {
    if (state.phase === "completed" || state.closed) return;
    if (["failed", "disconnected", "closed"].includes(pc.iceConnectionState)) fail("path-lost");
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
  note("measurement ready");
}

run().catch(error => {
  fail(error?.code || error?.message || "phone-failed");
});
