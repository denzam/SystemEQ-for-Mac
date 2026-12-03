export const CAPTURE_LIMITS = Object.freeze({
  sampleRates: Object.freeze([44100, 48000]),
  channels: 1,
  bitsPerSample: 16,
  minDurationMs: 1500,
  maxDurationMs: 30000,
  maxBytes: 4 * 1024 * 1024 - 44,
  maxFrames: Math.floor((4 * 1024 * 1024 - 44) / 2),
  permissionTimeoutMs: 5000,
  firstBlockTimeoutMs: 5000
});

export class CaptureError extends Error {
  constructor(code, message = code) {
    super(message);
    this.name = "CaptureError";
    this.code = code;
  }
}

function fail(code, message = code) {
  throw new CaptureError(code, message);
}

function clampSample(value) {
  if (!Number.isFinite(value)) return 0;
  return Math.max(-1, Math.min(1, value));
}

function sampleToInt16(value) {
  const scaled = clampSample(value) * 32767;
  return scaled >= 0 ? Math.round(scaled) : -Math.round(-scaled);
}

function writeInt16LE(target, offset, value) {
  target[offset] = value & 0xff;
  target[offset + 1] = (value >> 8) & 0xff;
}

export function floatToPcm16(samples) {
  if (!samples || typeof samples.length !== "number") fail("invalid-block");
  const pcm = new Uint8Array(samples.length * 2);
  for (let index = 0; index < samples.length; index++) {
    writeInt16LE(pcm, index * 2, sampleToInt16(samples[index]));
  }
  return pcm;
}

export function blockToMonoPcm16(block) {
  if (block instanceof Float32Array || block instanceof Float64Array) {
    return floatToPcm16(block);
  }
  if (Array.isArray(block)) {
    if (block.length === 0) return new Uint8Array(0);
    const channels = block.every(channel => ArrayBuffer.isView(channel) || Array.isArray(channel));
    if (!channels) {
      if (block.every(value => typeof value === "number")) return floatToPcm16(block);
      fail("invalid-block");
    }
    const length = block[0].length;
    if (!Number.isSafeInteger(length) || length <= 0) fail("invalid-block");
    for (const channel of block) {
      if (channel.length !== length) fail("invalid-block");
    }
    const mono = new Float64Array(length);
    for (let index = 0; index < length; index++) {
      let sum = 0;
      for (const channel of block) sum += Number(channel[index]);
      mono[index] = sum / block.length;
    }
    return floatToPcm16(mono);
  }
  fail("invalid-block");
}

function validateLimits(overrides) {
  const limits = {...CAPTURE_LIMITS, ...(overrides || {})};
  if (!Number.isSafeInteger(limits.maxBytes) || limits.maxBytes <= 0 || limits.maxBytes > CAPTURE_LIMITS.maxBytes) fail("invalid-config");
  if (!Number.isSafeInteger(limits.maxFrames) || limits.maxFrames <= 0 || limits.maxFrames > CAPTURE_LIMITS.maxFrames) fail("invalid-config");
  if (!Number.isSafeInteger(limits.minDurationMs) || limits.minDurationMs < CAPTURE_LIMITS.minDurationMs) fail("invalid-config");
  if (!Number.isSafeInteger(limits.maxDurationMs) || limits.maxDurationMs > CAPTURE_LIMITS.maxDurationMs || limits.maxDurationMs < limits.minDurationMs) fail("invalid-config");
  if (!Number.isSafeInteger(limits.permissionTimeoutMs) || limits.permissionTimeoutMs <= 0) fail("invalid-config");
  if (!Number.isSafeInteger(limits.firstBlockTimeoutMs) || limits.firstBlockTimeoutMs <= 0) fail("invalid-config");
  return limits;
}

function mediaErrorCode(error) {
  if (error instanceof CaptureError) return error.code;
  if (error?.name === "NotAllowedError" || error?.name === "SecurityError") return "permission-denied";
  if (error?.name === "NotFoundError" || error?.name === "DevicesNotFoundError") return "device-missing";
  if (error?.name === "OverconstrainedError") return "constraints-unsupported";
  return "permission-error";
}

function stopStream(stream) {
  if (!stream) return;
  const tracks = typeof stream.getTracks === "function" ? stream.getTracks() : [];
  for (const track of tracks) {
    try {
      track.stop();
    } catch {
    }
  }
}

function closeAudioContext(context) {
  if (!context) return;
  try {
    const closing = context.close();
    if (closing && typeof closing.catch === "function") closing.catch(() => {});
  } catch {
  }
}

export function createCaptureLifecycle(options = {}) {
  const {mediaDevices, audioContextFactory, sourceFactory} = options;
  if (!mediaDevices || typeof mediaDevices.getUserMedia !== "function") fail("invalid-config");
  if (typeof audioContextFactory !== "function") fail("invalid-config");
  if (typeof sourceFactory !== "function") fail("invalid-config");
  const limits = validateLimits(options.limits);
  let state = "idle";
  let stream = null;
  let tracks = [];
  let audioContext = null;
  let source = null;
  let sampleRate = 0;
  let chunks = [];
  let bytes = 0;
  let firstBlockSeen = false;
  let phaseTimer = null;
  let terminalError = null;
  let firstBlockTimer = null;
  let recordingTimer = null;
  let recordingFirstBlockSeen = false;
  let recordingReadyResolve = null;
  let recordingReadyReject = null;
  const trackHandlers = new Map();
  let readyResolve;
  let readyReject;
  const readyPromise = new Promise((resolve, reject) => {
    readyResolve = resolve;
    readyReject = reject;
  });
  readyPromise.catch(() => {});
  let rejectStopped;
  const stopped = new Promise((_, reject) => {
    rejectStopped = reject;
  });
  stopped.catch(() => {});

  function isTerminal() {
    return state === "completed" || state === "failed" || state === "cancelled" || state === "closed";
  }

  function clearPhaseTimer() {
    clearTimeout(phaseTimer);
    phaseTimer = null;
  }

  function waitForPhase(resource, timeoutMs, code) {
    const timeout = new Promise((_, reject) => {
      phaseTimer = setTimeout(() => reject(new CaptureError(code)), timeoutMs);
    });
    return Promise.race([resource, timeout, stopped]).finally(clearPhaseTimer);
  }

  function assertPreparing() {
    if (state !== "permission") throw terminalError ?? new CaptureError("closed");
  }

  function clearTimers() {
    clearPhaseTimer();
    if (firstBlockTimer !== null) {
      clearTimeout(firstBlockTimer);
      firstBlockTimer = null;
    }
    if (recordingTimer !== null) {
      clearTimeout(recordingTimer);
      recordingTimer = null;
    }
  }

  function removeTrackHandlers() {
    for (const [track, handlers] of trackHandlers) {
      track.removeEventListener?.("ended", handlers.onEnded);
      track.removeEventListener?.("error", handlers.onError);
    }
    trackHandlers.clear();
  }

  function closeContext() {
    closeAudioContext(audioContext);
    audioContext = null;
  }

  function clearBuffers() {
    chunks = [];
    bytes = 0;
    firstBlockSeen = false;
  }

  function cleanup(clear = true) {
    clearTimers();
    removeTrackHandlers();
    if (source) {
      try {
        source.stop();
      } catch {
      }
      source = null;
    }
    stopStream(stream);
    stream = null;
    tracks = [];
    closeContext();
    if (clear) clearBuffers();
  }

  function end(next, code) {
    if (isTerminal()) return;
    state = next;
    terminalError = new CaptureError(code);
    cleanup();
    rejectStopped(terminalError);
    readyReject(terminalError);
    if (recordingReadyReject) {
      const reject = recordingReadyReject;
      recordingReadyReject = null;
      recordingReadyResolve = null;
      reject(terminalError);
    }
  }

  function failNow(code) {
    end("failed", code);
  }

  function attachTrackHandlers() {
    for (const track of tracks) {
      const onEnded = () => {
        failNow("track-ended");
      };
      const onError = () => {
        failNow("track-error");
      };
      track.addEventListener?.("ended", onEnded);
      track.addEventListener?.("error", onError);
      trackHandlers.set(track, {onEnded, onError});
    }
  }

  function onBlock(block) {
    if (state !== "active" && state !== "ready" && state !== "recording") return;
    let pcm;
    try {
      pcm = blockToMonoPcm16(block);
    } catch {
      failNow("invalid-block");
      return;
    }
    if (pcm.length === 0) return;
    if (state === "ready") return;
    const nextBytes = bytes + pcm.length;
    const nextFrames = nextBytes / 2;
    if (nextBytes > limits.maxBytes || nextFrames > limits.maxFrames || (nextFrames * 1000) / sampleRate > limits.maxDurationMs) {
      failNow("overflow");
      return;
    }
    chunks.push(pcm);
    bytes = nextBytes;
    if (state === "recording" && !recordingFirstBlockSeen) {
      recordingFirstBlockSeen = true;
      if (recordingTimer !== null) {
        clearTimeout(recordingTimer);
        recordingTimer = null;
      }
      const resolve = recordingReadyResolve;
      recordingReadyResolve = null;
      recordingReadyReject = null;
      if (resolve) resolve({sampleRate, firstFrameBytes: pcm.length, bufferedBytes: bytes, frameCount: nextFrames});
    }
    if (!firstBlockSeen) {
      firstBlockSeen = true;
      if (firstBlockTimer !== null) {
        clearTimeout(firstBlockTimer);
        firstBlockTimer = null;
      }
      state = "ready";
      readyResolve({ready: true, sampleRate, firstFrameBytes: pcm.length, bufferedBytes: bytes, frameCount: nextFrames});
    }
  }

  async function begin(beginOptions = {}) {
    if (state !== "idle") throw new CaptureError("invalid-state");
    if (beginOptions.userGesture !== true) {
      state = "failed";
      throw new CaptureError("user-gesture-required");
    }
    if (beginOptions.secureContext !== true) {
      state = "failed";
      throw new CaptureError("secure-context-required");
    }
    const authorization = beginOptions.authorization;
    if (!authorization || authorization.direct !== true || authorization.pairingLive !== true || authorization.channelOpen !== true) {
      state = "failed";
      throw new CaptureError("session-not-authorized");
    }
    state = "permission";
    const mediaPromise = Promise.resolve().then(() => {
      assertPreparing();
      return mediaDevices.getUserMedia({audio: {channelCount: 1}, video: false});
    });
    let media;
    try {
      media = await waitForPhase(mediaPromise, limits.permissionTimeoutMs, "permission-timeout");
    } catch (error) {
      const code = mediaErrorCode(error);
      failNow(code);
      mediaPromise.then(stopStream, () => {});
      throw terminalError;
    }
    if (state !== "permission") {
      stopStream(media);
      assertPreparing();
    }
    stream = media;
    const audioTracks = typeof stream.getAudioTracks === "function" ? stream.getAudioTracks() : stream.getTracks();
    if (!audioTracks || audioTracks.length === 0) {
      failNow("missing-audio-track");
      throw terminalError;
    }
    if (audioTracks.some(track => track.readyState === "ended")) {
      failNow("track-ended");
      throw terminalError;
    }
    tracks = typeof stream.getTracks === "function" ? stream.getTracks() : audioTracks;
    attachTrackHandlers();
    const contextPromise = Promise.resolve().then(() => {
      assertPreparing();
      return audioContextFactory();
    });
    let context;
    try {
      context = await waitForPhase(contextPromise, limits.firstBlockTimeoutMs, "audio-context-timeout");
    } catch (error) {
      failNow(error instanceof CaptureError ? error.code : "audio-context-failed");
      contextPromise.then(closeAudioContext, () => {});
      throw terminalError;
    }
    if (state !== "permission") {
      closeAudioContext(context);
      assertPreparing();
    }
    audioContext = context;
    if (!audioContext || !CAPTURE_LIMITS.sampleRates.includes(audioContext.sampleRate)) {
      failNow("unsupported-sample-rate");
      throw new CaptureError("unsupported-sample-rate");
    }
    sampleRate = audioContext.sampleRate;
    state = "active";
    try {
      source = sourceFactory({stream, audioContext});
      if (!source || typeof source.start !== "function" || typeof source.stop !== "function") {
        failNow("source-unavailable");
        throw new CaptureError("source-unavailable");
      }
    } catch (error) {
      failNow(error instanceof CaptureError ? error.code : "source-unavailable");
      throw terminalError;
    }
    firstBlockTimer = setTimeout(() => failNow("first-block-timeout"), limits.firstBlockTimeoutMs);
    try {
      source.start(onBlock);
    } catch {
      failNow("source-start-failed");
      throw new CaptureError("source-start-failed");
    }
    const ready = await readyPromise;
    if (state !== "ready") throw terminalError ?? new CaptureError("closed");
    return ready;
  }

  function startRecording() {
    if (state !== "ready") throw new CaptureError("invalid-state");
    clearBuffers();
    firstBlockSeen = true;
    state = "recording";
    recordingFirstBlockSeen = false;
    return new Promise((resolve, reject) => {
      recordingReadyResolve = resolve;
      recordingReadyReject = reject;
      recordingTimer = setTimeout(() => {
        recordingTimer = null;
        failNow("first-block-timeout");
      }, limits.firstBlockTimeoutMs);
    });
  }

  function finish() {
    if (state !== "recording" || !recordingFirstBlockSeen) {
      failNow("invalid-state");
      throw new CaptureError("invalid-state");
    }
    const frames = bytes / 2;
    const durationMs = (frames * 1000) / sampleRate;
    if (frames < Math.ceil((sampleRate * limits.minDurationMs) / 1000) || durationMs > limits.maxDurationMs || bytes > limits.maxBytes || frames > limits.maxFrames) {
      failNow("invalid-recording");
      throw new CaptureError("invalid-recording");
    }
    const pcm = new Uint8Array(bytes);
    let offset = 0;
    for (const chunk of chunks) {
      pcm.set(chunk, offset);
      offset += chunk.length;
    }
    state = "completed";
    cleanup(false);
    clearBuffers();
    return {pcm, sampleRate, frameCount: frames, durationMs};
  }

  function cancel() {
    end("cancelled", "cancelled");
  }

  function close() {
    end("closed", "closed");
  }

  return {
    begin,
    startRecording,
    finish,
    cancel,
    close,
    get state() {
      return state;
    },
    get sampleRate() {
      return sampleRate;
    },
    get bufferedBytes() {
      return bytes;
    },
    get frameCount() {
      return bytes / 2;
    },
    get errorCode() {
      return terminalError?.code ?? null;
    }
  };
}
