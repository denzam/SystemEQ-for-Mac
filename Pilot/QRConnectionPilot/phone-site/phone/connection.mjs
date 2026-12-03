import {createPhoneSession, waitForOffer} from "./vendor/secure-link.mjs";

const state = {
  status: "starting",
  connected: false,
  micRequested: false,
  captureStarted: false,
  audioPlayed: false,
  error: null,
  step: "configuration"
};
window.__pilotState = state;

const statusElement = document.getElementById("status");
const detailElement = document.getElementById("detail");
const lifetime = new AbortController();
let pc = null;
let session = null;
let expiryTimer = null;

function setStatus(text, detail = "") {
  state.status = text;
  if (statusElement) {
    statusElement.textContent = text;
    statusElement.className = text === "connected" ? "connected" : text === "failed" ? "failed" : "";
  }
  if (detailElement) {
    detailElement.textContent = detail;
  }
}

function stop() {
  if (lifetime.signal.aborted) return;
  lifetime.abort();
  clearTimeout(expiryTimer);
  state.connected = false;
  pc?.close();
  session?.relay.stop();
  session?.pairing.close("closed");
  pc = null;
  session = null;
}

function candidateSummary(sdp) {
  if (typeof sdp !== "string") return "0/0";
  let mdns = 0;
  let ip = 0;
  for (const line of sdp.split(/\r?\n/)) {
    if (!line.startsWith("a=candidate:")) continue;
    const addr = line.slice("a=candidate:".length).trim().split(/\s+/)[4] || "";
    if (addr.endsWith(".local")) mdns += 1;
    else if (addr) ip += 1;
  }
  return `${mdns}m/${ip}i`;
}

function end(status, code, extra = "") {
  if (lifetime.signal.aborted) return;
  const base = code ? `Етап: ${state.step}. Код: ${code}.` : "";
  const detail = extra ? `${base} ${extra}`.trim() : base;
  state.error = code || null;
  setStatus(status, detail);
  stop();
}

function errorCode(code) {
  return Object.assign(new Error(code), {code});
}

function checkActive() {
  if (lifetime.signal.aborted) throw new DOMException("Connection ended.", "AbortError");
}

function bounded(promise, seconds, code) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => settle(reject, errorCode(code)), seconds * 1000);
    const aborted = () => settle(reject, new DOMException("Connection ended.", "AbortError"));
    function settle(handler, value) {
      clearTimeout(timer);
      lifetime.signal.removeEventListener("abort", aborted);
      handler(value);
    }
    lifetime.signal.addEventListener("abort", aborted, {once: true});
    if (lifetime.signal.aborted) aborted();
    promise.then(value => settle(resolve, value), error => settle(reject, error));
  });
}

function waitForGathering(target) {
  if (target.iceGatheringState === "complete") return Promise.resolve();
  return new Promise(resolve => {
    function cleanup() {
      target.removeEventListener("icegatheringstatechange", check);
      lifetime.signal.removeEventListener("abort", cleanup);
    }
    function check() {
      if (target.iceGatheringState !== "complete") return;
      cleanup();
      resolve();
    }
    target.addEventListener("icegatheringstatechange", check);
    lifetime.signal.addEventListener("abort", cleanup, {once: true});
    check();
  });
}

function waitForChannel(target) {
  return new Promise((resolve, reject) => {
    target.ondatachannel = event => {
      const channel = event.channel;
      if (channel.label !== "stage3b2") {
        channel.close();
        reject(errorCode("unexpected-channel"));
        return;
      }
      channel.addEventListener("close", () => end("stopped"), {once: true});
      channel.addEventListener("error", () => end("failed", "channel-error"), {once: true});
      if (channel.readyState === "open") resolve(channel);
      else channel.addEventListener("open", () => resolve(channel), {once: true});
    };
    target.onconnectionstatechange = () => {
      if (target.connectionState === "failed") end("failed", "ice-connection-failed");
      if (["closed", "disconnected"].includes(target.connectionState)) end("stopped", "connection-closed");
    };
  });
}

async function run() {
  setStatus("Preparing…");
  const origin = window.location.origin;
  const opened = await createPhoneSession({
    config: {
      pageUrl: origin + "/stage3a/peer.html",
      pageOrigin: origin,
      relayOrigin: origin
    },
    link: window.location.href,
    locationLike: window.location,
    historyLike: window.history,
    signal: lifetime.signal
  });
  if (lifetime.signal.aborted) {
    opened.relay.stop();
    opened.pairing.close("closed");
    return;
  }
  session = opened;
  const remaining = opened.parsed.expiresAt - Date.now();
  if (remaining <= 0) throw errorCode("expired");
  expiryTimer = setTimeout(() => end("expired", "session-expired"), remaining);
  setStatus("Waiting for the Mac…");
  state.step = "offer";
  const offer = await waitForOffer(opened.relay, opened.pairing, {
    after: 0,
    maxPolls: 200,
    signal: lifetime.signal
  });
  checkActive();
  state.step = "ice";
  const target = new RTCPeerConnection({iceServers: []});
  pc = target;
  const channelPromise = waitForChannel(target);
  channelPromise.catch(() => {});
  await bounded(target.setRemoteDescription({type: "offer", sdp: offer.view.sdp}), 10, "remote-description-timeout");
  const answer = await bounded(target.createAnswer(), 10, "answer-timeout");
  await bounded(target.setLocalDescription(answer), 10, "local-description-timeout");
  await bounded(waitForGathering(target), 15, "ice-gathering-timeout");
  checkActive();
  if (!target.localDescription || typeof target.localDescription.sdp !== "string") {
    throw errorCode("missing-local-description");
  }
  const encrypted = await bounded(opened.pairing.sealAnswer(target.localDescription.sdp), 10, "seal-answer-timeout");
  checkActive();
  state.step = "answer";
  await opened.relay.send(encrypted);
  state.step = "channel";
  await bounded(channelPromise, 20, "data-channel-timeout");
  checkActive();
  state.connected = true;
  setStatus("connected", "Authenticated DataChannel open. Microphone and sound are disabled.");
}

window.addEventListener("pagehide", stop, {once: true});
if (!window.location.hash) {
  setStatus("Scan the QR code", "Open the pilot on your Mac and scan its QR code with your phone camera.");
} else {
  run().catch(error => {
    const code = error?.code || error?.name;
    const safeCode = typeof code === "string" && /^[a-zA-Z0-9-]{1,60}$/.test(code) ? code : "connection-failed";
    const expired = ["expired", "expired-qr", "session-expired", "message-expired"].includes(safeCode);
    const extra = pc && safeCode === "data-channel-timeout"
      ? `(${pc.iceConnectionState}/${pc.connectionState} L:${candidateSummary(pc.localDescription?.sdp)} R:${candidateSummary(pc.remoteDescription?.sdp)})`
      : "";
    end(expired ? "expired" : "failed", safeCode, extra);
  });
}
