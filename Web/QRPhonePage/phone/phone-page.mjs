import {startPhoneApp} from "./phone-app.mjs";

const statusNode = document.getElementById("status");
const errorNode = document.getElementById("error");
const startButton = document.getElementById("start");
let controller = null;

window.__qrPhonePage = {
  inspectSelectedPair: () => controller?.inspectSelectedPair() || Promise.resolve(null),
  snapshot: () => controller?.snapshot() || null
};

function status(text) {
  if (statusNode) statusNode.textContent = String(text);
}

function error(text) {
  if (errorNode) errorNode.textContent = String(text);
}

function requestMicrophone({sampleRate}) {
  if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== "function") {
    throw new Error("permission-provider-required");
  }
  return navigator.mediaDevices.getUserMedia({
    audio: {
      channelCount: 1,
      sampleRate,
      echoCancellation: false,
      noiseSuppression: false,
      autoGainControl: false
    },
    video: false
  });
}

startButton?.addEventListener("click", async () => {
  if (!controller) return;
  startButton.disabled = true;
  error("");
  status("Requesting microphone...");
  try {
    await controller.startCapture();
    status("Microphone ready. Waiting for the Mac...");
  } catch (failure) {
    startButton.disabled = false;
    error(failure?.code || failure?.message || "capture-failed");
    status("Microphone could not start");
  }
});

window.addEventListener("pagehide", () => {
  controller?.close();
});

startPhoneApp({
  requestStream: requestMicrophone,
  userActivation: navigator.userActivation,
  locationLike: window.location,
  historyLike: window.history,
  onStatus: status,
  onEvent: event => {
    if (event.name === "phone-ready-sent") status("Microphone ready. Waiting for the Mac...");
    if (event.name === "recording-active") status("Recording...");
    if (event.name === "complete-sent") status("Sending measurement...");
  }
}).then(value => {
  controller = value;
  if (startButton) startButton.disabled = false;
  status("Microphone permission is requested only when you tap Start.");
}).catch(failure => {
  error(failure?.code || failure?.message || "phone-failed");
  status("Measurement could not start");
});
