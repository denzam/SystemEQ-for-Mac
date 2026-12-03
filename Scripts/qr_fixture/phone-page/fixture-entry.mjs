import {startPhoneApp} from "../phone-app.mjs";

const mode = document.querySelector('meta[name="systemeq-fixture-mode"]')?.content || "positive";
const statusNode = document.getElementById("status");
const errorNode = document.getElementById("error");
const abortController = new AbortController();
let controller = null;
let oscillator = null;
let oscillatorGain = null;
let oscillatorContext = null;

function status(text) {
  if (statusNode) statusNode.textContent = String(text);
}

function error(text) {
  if (errorNode) errorNode.textContent = String(text);
}

function post(event) {
  try {
    window.webkit?.messageHandlers?.qrPhoneFixture?.postMessage(event);
  } catch {
  }
}

async function oscillatorStream({audioContext}) {
  await audioContext.resume();
  oscillatorContext = audioContext;
  oscillator = audioContext.createOscillator();
  oscillatorGain = audioContext.createGain();
  const destination = audioContext.createMediaStreamDestination();
  oscillator.type = "sine";
  oscillator.frequency.value = 1000;
  oscillatorGain.gain.value = 0;
  oscillator.connect(oscillatorGain);
  oscillatorGain.connect(destination);
  oscillator.start();
  if (mode === "ended") {
    setTimeout(() => {
      for (const track of destination.stream.getTracks()) track.stop();
    }, 50);
  }
  return destination.stream;
}

function startFixtureSweep() {
  if (!oscillator || !oscillatorGain || !oscillatorContext) return;
  const now = oscillatorContext.currentTime;
  const lead = 0.15;
  const preamble = 0.06;
  const quiet = 0.43;
  const sweep = 3.0;
  const start = now + lead;
  const sweepStart = start + preamble + quiet;
  oscillatorGain.gain.cancelScheduledValues(now);
  oscillatorGain.gain.setValueAtTime(0, now);
  oscillatorGain.gain.setValueAtTime(0, start);
  oscillatorGain.gain.linearRampToValueAtTime(0.55, start + 0.005);
  oscillatorGain.gain.setValueAtTime(0.55, start + preamble - 0.005);
  oscillatorGain.gain.linearRampToValueAtTime(0, start + preamble);
  oscillatorGain.gain.setValueAtTime(0, sweepStart);
  oscillatorGain.gain.linearRampToValueAtTime(0.55, sweepStart + 0.02);
  oscillatorGain.gain.setValueAtTime(0.55, sweepStart + sweep - 0.02);
  oscillatorGain.gain.linearRampToValueAtTime(0, sweepStart + sweep);
  oscillator.frequency.cancelScheduledValues(now);
  oscillator.frequency.setValueAtTime(1000, now);
  oscillator.frequency.setValueAtTime(1000, start);
  oscillator.frequency.setValueAtTime(40, sweepStart);
  oscillator.frequency.exponentialRampToValueAtTime(8000, sweepStart + sweep);
}

function requestStream(options) {
  if (mode === "deny") {
    const denied = new Error("denied");
    denied.name = "NotAllowedError";
    return Promise.reject(denied);
  }
  if (mode === "empty") return new MediaStream();
  return oscillatorStream(options);
}

const link = window.location.origin + "/stage3a/peer.html?role=phone" + window.location.hash;
const locationLike = {
  origin: window.location.origin,
  pathname: "/stage3a/peer.html",
  search: "?role=phone",
  hash: window.location.hash,
  href: link
};
const historyLike = {
  replaceState(_state, _title, url) {
    if (typeof url === "string") {
      const index = url.indexOf("#");
      locationLike.hash = index >= 0 ? url.slice(index) : "";
    }
  }
};

status("Connecting…");
startPhoneApp({
  link,
  relayOrigin: window.location.origin,
  locationLike,
  historyLike,
  requestStream,
  audioContextOptions: mode === "rate"
    ? {sampleRate: 48000, latencyHint: "interactive"}
    : undefined,
  userActivation: {isActive: true},
  onEvent: event => {
    post(event);
    if (event.name === "recording-active") startFixtureSweep();
  },
  onStatus: status
}).then(async value => {
  controller = value;
  window.__qrPhoneFixture = {
    get mode() {
      return mode;
    },
    snapshot: () => controller?.snapshot() || null,
    inspectSelectedPair: () => controller?.inspectSelectedPair() || Promise.resolve(null)
  };
  status("Channel ready");
  if (mode === "deny" || mode === "empty" || mode === "cancel") {
    if (mode === "cancel") {
      const pending = controller.startCapture();
      controller.cancel();
      await pending.catch(() => {});
      return;
    }
    await controller.startCapture().catch(failure => {
      error(failure?.code || failure?.message || "capture-failed");
    });
    return;
  }
  await controller.startCapture().catch(failure => {
    const snapshot = controller.snapshot();
    post({
      name: "fixture-capture-failure",
      wallAt: Date.now(),
      code: failure?.code || failure?.message || "capture-failed",
      errors: snapshot?.captureCleanup?.errors || []
    });
  });
}).catch(failure => {
  const code = failure?.code || failure?.message || "phone-failed";
  error(code);
  post({name: "fixture-failure", wallAt: Date.now(), code});
});

window.addEventListener("pagehide", () => {
  abortController.abort();
  try {
    oscillator?.stop();
  } catch {
  }
  controller?.close();
});
