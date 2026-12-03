import {CAPTURE_LIMITS, CaptureError, createCaptureLifecycle} from "./capture-lifecycle.mjs";

export const CAPABILITY_ERRORS = Object.freeze({
  secureContext: "secure-context-required",
  audioContext: "audio-context-unsupported",
  audioWorklet: "audio-worklet-unsupported"
});

export function checkCaptureCapabilities(options = {}) {
  const windowRef = options.windowRef || globalThis;
  const secureContext = options.secureContext === undefined ? windowRef.isSecureContext === true : options.secureContext === true;
  if (!secureContext) return {ok: false, code: CAPABILITY_ERRORS.secureContext};
  const AudioContextClass = windowRef.AudioContext || windowRef.webkitAudioContext;
  if (typeof AudioContextClass !== "function") return {ok: false, code: CAPABILITY_ERRORS.audioContext};
  const workletAvailable = options.audioWorkletAvailable === undefined
    ? typeof windowRef.AudioWorkletNode === "function" && Boolean(AudioContextClass.prototype && "audioWorklet" in AudioContextClass.prototype)
    : options.audioWorkletAvailable === true;
  if (!workletAvailable) return {ok: false, code: CAPABILITY_ERRORS.audioWorklet};
  return {ok: true, code: null};
}

export function validateWorkletBlock(data) {
  if (!data || data.type !== "block") return null;
  if (!(data.samples instanceof Float32Array)) throw new CaptureError("invalid-block");
  return data.samples;
}

function mediaErrorCode(error) {
  if (error?.name === "NotAllowedError" || error?.name === "SecurityError") return "permission-denied";
  if (error?.name === "NotFoundError" || error?.name === "DevicesNotFoundError") return "device-missing";
  if (error?.name === "OverconstrainedError") return "constraints-unsupported";
  return "permission-error";
}

function sessionLive(snapshot) {
  return Boolean(snapshot) &&
    snapshot.macApproved === true &&
    snapshot.directPair === true &&
    snapshot.pairingLive === true &&
    snapshot.channelOpen === true;
}

const TERMINAL = new Set(["completed", "failed", "cancelled", "closed"]);

function createCleanupState() {
  return {
    graphCreated: false,
    contextClosed: false,
    closeTimedOut: false,
    trackStopped: false,
    trackCount: 0,
    streamCount: 0,
    lateTrackCount: 0,
    lateTrackStopped: false,
    portClosed: false,
    nodesDisconnected: false,
    buffersCleared: false,
    nodeFailures: 0,
    errors: []
  };
}

export function createBrowserCaptureAdapter(options = {}) {
  const windowRef = options.windowRef || globalThis;
  const AudioContextClass = windowRef.AudioContext || windowRef.webkitAudioContext;
  const workletUrl = options.workletUrl;
  const session = options.session;
  const userActivation = options.userActivation || windowRef.navigator?.userActivation;
  const limits = options.limits;
  const audioContextOptions = options.audioContextOptions || {};
  const requestStream = typeof options.requestStream === "function" ? options.requestStream : null;
  const sourceMode = options.sourceMode;
  const processorName = typeof options.processorName === "string" && options.processorName.length > 0 ? options.processorName : "stage3c2-capture";
  const expiryMs = Number.isFinite(options.expiryMs) && options.expiryMs > 0
    ? options.expiryMs
    : limits?.maxDurationMs ?? CAPTURE_LIMITS.maxDurationMs;
  const setupTimeoutMs = limits?.firstBlockTimeoutMs ?? CAPTURE_LIMITS.firstBlockTimeoutMs;
  const audioContextFactory = typeof options.audioContextFactory === "function"
    ? options.audioContextFactory
    : () => new AudioContextClass(audioContextOptions);
  const cleanupState = createCleanupState();
  let state = "idle";
  let lifecycle = null;
  let audioContext = null;
  let destination = null;
  let sinkStream = null;
  let providerStream = null;
  let prefetchedStream = null;
  let node = null;
  let gain = null;
  let probe = null;
  let inputNode = null;
  let source = null;
  let ready = null;
  let cancelled = false;
  let lastError = null;
  let terminalHint = null;
  let trackWatchers = [];
  let expiryTimer = null;
  let cleanupPromise = Promise.resolve();
  let lastContextState = "none";
  let workletSampleRate = 0;
  let outputPeak = 0;
  let stopReason = null;
  let rejectStop = null;
  const stopped = new Promise((_, reject) => {
    rejectStop = reject;
  });
  stopped.catch(() => {});

  function isTerminal() {
    return TERMINAL.has(state);
  }

  function snapshot() {
    try {
      return typeof session?.snapshot === "function" ? session.snapshot() : null;
    } catch (error) {
      recordError("session-snapshot", error);
      return null;
    }
  }

  function capabilities() {
    return checkCaptureCapabilities({windowRef});
  }

  function canRecord() {
    return state === "idle" &&
      capabilities().ok === true &&
      sessionLive(snapshot()) &&
      requestStream !== null &&
      (sourceMode === "synthetic" || sourceMode === "input") &&
      typeof workletUrl === "string" &&
      workletUrl.length > 0;
  }

  function recordError(stage, error) {
    const name = error && error.name ? String(error.name) : "Error";
    cleanupState.errors.push(stage + ":" + name);
  }

  function attempt(stage, action) {
    try {
      action();
      return true;
    } catch (error) {
      recordError(stage, error);
      return false;
    }
  }

  function signalStop(reason) {
    if (stopReason !== null) return;
    stopReason = reason;
    rejectStop(new CaptureError(reason));
  }

  function waitForStep(resource, timeoutCode, failureCode, timeoutMs = setupTimeoutMs) {
    let timer = null;
    const timeout = new Promise((_, reject) => {
      timer = setTimeout(() => reject(new CaptureError(timeoutCode)), timeoutMs);
    });
    return Promise.race([Promise.resolve(resource), timeout, stopped]).catch(error => {
      if (error instanceof CaptureError) throw error;
      throw new CaptureError(typeof failureCode === "function" ? failureCode(error) : failureCode);
    }).finally(() => {
      if (timer !== null) clearTimeout(timer);
    });
  }

  function clearExpiryTimer() {
    if (expiryTimer !== null) {
      clearTimeout(expiryTimer);
      expiryTimer = null;
    }
  }

  function startExpiryTimer() {
    clearExpiryTimer();
    expiryTimer = setTimeout(() => {
      expiryTimer = null;
      if (state === "ready") cancelInternal("expired");
    }, expiryMs);
  }

  function stopLateStream(candidate) {
    if (!candidate || typeof candidate.getTracks !== "function") return;
    const tracks = candidate.getTracks();
    if (tracks.length === 0) return;
    cleanupState.lateTrackCount = tracks.length;
    let stopped = true;
    for (const track of tracks) {
      if (!attempt("late-track-stop", () => track.stop())) stopped = false;
    }
    cleanupState.lateTrackStopped = stopped && tracks.every(track => track.readyState === "ended");
  }

  function stopStreams() {
    const streams = [];
    const seenStreams = new Set();
    for (const candidate of [sinkStream, providerStream]) {
      if (!candidate || seenStreams.has(candidate)) continue;
      seenStreams.add(candidate);
      streams.push(candidate);
    }
    sinkStream = null;
    providerStream = null;
    const tracks = [];
    const seenTracks = new Set();
    for (const candidate of streams) {
      const list = typeof candidate.getTracks === "function" ? candidate.getTracks() : [];
      for (const track of list) {
        if (seenTracks.has(track)) continue;
        seenTracks.add(track);
        tracks.push(track);
      }
    }
    cleanupState.streamCount = streams.length > 0 ? streams.length : cleanupState.streamCount;
    cleanupState.trackCount = tracks.length > 0 ? tracks.length : cleanupState.trackCount;
    let stopped = true;
    for (const track of tracks) {
      if (!attempt("track-stop", () => track.stop())) stopped = false;
    }
    if (tracks.length > 0) {
      cleanupState.trackStopped = stopped && tracks.every(track => track.readyState === "ended");
    }
  }

  function clearTrackWatchers() {
    for (const watcher of trackWatchers) {
      watcher.track.removeEventListener?.("ended", watcher.onEnded);
      watcher.track.removeEventListener?.("error", watcher.onError);
    }
    trackWatchers = [];
  }

  function tracksEnded() {
    const candidates = [providerStream, sinkStream];
    for (const candidate of candidates) {
      const tracks = candidate && typeof candidate.getTracks === "function" ? candidate.getTracks() : [];
      if (tracks.some(track => track.readyState === "ended")) return true;
    }
    return false;
  }

  function watchTracks(candidate) {
    const tracks = candidate && typeof candidate.getTracks === "function" ? candidate.getTracks() : [];
    for (const track of tracks) {
      const onEnded = () => {
        terminalHint = "track-ended";
      };
      const onError = () => {
        terminalHint = "track-error";
      };
      if (typeof track.addEventListener === "function" && typeof track.removeEventListener === "function") {
        track.addEventListener("ended", onEnded);
        track.addEventListener("error", onError);
        trackWatchers.push({track, onEnded, onError});
      }
    }
    return candidate;
  }

  function settleContextState(context) {
    lastContextState = context.state;
    cleanupState.contextClosed = context.state === "closed";
    if (!cleanupState.contextClosed) cleanupState.closeTimedOut = true;
  }

  function awaitContextClose(context) {
    return new Promise(resolve => {
      const deadline = Date.now() + 1000;
      const check = () => {
        if (context.state === "closed" || Date.now() >= deadline) {
          settleContextState(context);
          resolve();
          return;
        }
        setTimeout(check, 20);
      };
      check();
    });
  }

  function closeContext() {
    const context = audioContext;
    if (!context) {
      if (lastContextState !== "closing" && !cleanupState.closeTimedOut) cleanupState.contextClosed = true;
      return Promise.resolve();
    }
    audioContext = null;
    if (context.state === "closed") {
      lastContextState = "closed";
      cleanupState.contextClosed = true;
      return Promise.resolve();
    }
    if (context.state === "closing") {
      lastContextState = "closing";
      return awaitContextClose(context);
    }
    try {
      const closing = context.close();
      lastContextState = "closing";
      return new Promise(resolve => {
        let settled = false;
        let timer = null;
        const finish = () => {
          if (settled) return;
          settled = true;
          if (timer !== null) clearTimeout(timer);
          settleContextState(context);
          resolve();
        };
        timer = setTimeout(finish, 1000);
        Promise.resolve(closing).then(finish, error => {
          recordError("context-close", error);
          finish();
        });
      });
    } catch (error) {
      recordError("context-close", error);
      return awaitContextClose(context);
    }
  }

  function cleanupGraph() {
    clearExpiryTimer();
    if (source) {
      const active = source;
      source = null;
      attempt("source-stop", () => active.stop());
    }
    if (node) {
      const active = node;
      node = null;
      if (!cleanupState.portClosed) {
        cleanupState.portClosed = attempt("port-close", () => active.port.close());
      }
      if (!attempt("node-disconnect", () => active.disconnect())) cleanupState.nodeFailures += 1;
    }
    if (gain) {
      const active = gain;
      gain = null;
      if (!attempt("gain-disconnect", () => active.disconnect())) cleanupState.nodeFailures += 1;
    }
    if (probe) {
      const active = probe;
      probe = null;
      if (!attempt("probe-disconnect", () => active.disconnect())) cleanupState.nodeFailures += 1;
    }
    if (inputNode) {
      const active = inputNode;
      inputNode = null;
      if (!attempt("input-disconnect", () => active.disconnect())) cleanupState.nodeFailures += 1;
    }
    clearTrackWatchers();
    stopStreams();
    destination = null;
    cleanupState.buffersCleared = true;
    cleanupState.nodesDisconnected = cleanupState.graphCreated === true && cleanupState.nodeFailures === 0;
    cleanupPromise = cleanupPromise.then(() => closeContext()).catch(error => recordError("cleanup", error));
    return cleanupPromise;
  }

  function syncLifecycleTerminal() {
    const current = lifecycle;
    if (!current || isTerminal()) return;
    const next = current.state;
    if (next !== "failed" && next !== "cancelled" && next !== "closed") return;
    const code = current.errorCode || terminalHint || "capture-stopped";
    lifecycle = null;
    cancelled = next !== "failed";
    state = next;
    lastError = next === "failed" ? lastError || code : next;
    signalStop(next === "failed" ? code : next);
    cleanupGraph();
  }

  function cancelInternal(reason) {
    if (isTerminal()) return;
    cancelled = true;
    state = reason === "closed" ? "closed" : reason === "cancelled" ? "cancelled" : "failed";
    lastError = reason;
    signalStop(reason);
    const current = lifecycle;
    lifecycle = null;
    if (current) attempt("lifecycle-cancel", () => current.cancel());
    cleanupGraph();
  }

  function assertPreparing() {
    if (state === "preparing" && !cancelled) return;
    throw new CaptureError(state === "closed" ? "closed" : state === "cancelled" ? "cancelled" : "capture-stopped");
  }

  function rejectPreflight(code) {
    state = "idle";
    lastError = code;
    throw new CaptureError(code);
  }

  function createSource(context, mediaStream) {
    if (sourceMode === "input" && (!mediaStream || mediaStream === sinkStream)) {
      throw new CaptureError("input-stream-required");
    }
    let workletNode;
    try {
      workletNode = new windowRef.AudioWorkletNode(context, processorName, {
        numberOfInputs: sourceMode === "input" ? 1 : 0,
        numberOfOutputs: 1,
        outputChannelCount: [1]
      });
    } catch (error) {
      throw new CaptureError("worklet-node:" + (error?.name || "Error"));
    }
    node = workletNode;
    const silentGain = context.createGain();
    gain = silentGain;
    const analyser = context.createAnalyser();
    probe = analyser;
    analyser.fftSize = 256;
    if (sourceMode === "input") {
      let mediaSource;
      try {
        mediaSource = context.createMediaStreamSource(mediaStream);
      } catch (error) {
        throw new CaptureError("media-source:" + (error?.name || "Error"));
      }
      inputNode = mediaSource;
      mediaSource.connect(workletNode);
    }
    cleanupState.graphCreated = true;
    silentGain.gain.value = 0;
    workletNode.connect(silentGain);
    silentGain.connect(destination);
    silentGain.connect(analyser);
    let onBlock = null;
    let stopped = false;
    workletNode.port.onmessage = event => {
      const data = event?.data;
      if (data?.type === "ready") {
        workletSampleRate = Number(data.sampleRate) || 0;
        return;
      }
      if (stopped || !onBlock || data?.type !== "block") return;
      let samples;
      try {
        samples = validateWorkletBlock(data);
      } catch {
        cancelInternal("invalid-block");
        return;
      }
      if (!samples || samples.length === 0) return;
      if (cancelled || !sessionLive(snapshot())) {
        cancelInternal("route-lost");
        return;
      }
      if (tracksEnded()) {
        cancelInternal("track-ended");
        return;
      }
      onBlock(samples);
    };
    source = {
      start(callback) {
        onBlock = callback;
        attempt("port-start", () => workletNode.port.postMessage({type: "start"}));
      },
      stop() {
        if (stopped) return;
        stopped = true;
        attempt("port-stop", () => workletNode.port.postMessage({type: "stop"}));
        cleanupState.portClosed = attempt("port-close", () => workletNode.port.close());
        const nodeOk = attempt("node-disconnect", () => workletNode.disconnect());
        const gainOk = attempt("gain-disconnect", () => silentGain.disconnect());
        const inputOk = inputNode ? attempt("input-disconnect", () => inputNode.disconnect()) : true;
        if (!nodeOk || !gainOk || !inputOk) cleanupState.nodeFailures += 1;
        if (node === workletNode) node = null;
        if (gain === silentGain) gain = null;
        if (inputNode) inputNode = null;
        cleanupState.nodesDisconnected = cleanupState.graphCreated === true && cleanupState.nodeFailures === 0;
        queueMicrotask(syncLifecycleTerminal);
      }
    };
    return source;
  }

  function readOutputPeak() {
    if (!probe) return 0;
    const data = new Float32Array(probe.fftSize);
    probe.getFloatTimeDomainData(data);
    let peak = 0;
    for (let index = 0; index < data.length; index++) {
      const value = Math.abs(data[index]);
      if (value > peak) peak = value;
    }
    if (peak > outputPeak) outputPeak = peak;
    return peak;
  }

  async function begin() {
    if (state !== "idle") throw new CaptureError("invalid-state");
    if (sourceMode !== "synthetic" && sourceMode !== "input") rejectPreflight("source-mode-required");
    const capability = capabilities();
    if (!capability.ok) rejectPreflight(capability.code);
    if (typeof workletUrl !== "string" || workletUrl.length === 0) rejectPreflight("worklet-url-required");
    if (requestStream === null) rejectPreflight("permission-provider-required");
    if (!sessionLive(snapshot())) rejectPreflight("session-not-authorized");
    if (userActivation?.isActive !== true) rejectPreflight("user-activation-required");
    state = "preparing";
    cancelled = false;
    lastError = null;
    terminalHint = null;
    prefetchedStream = null;
    outputPeak = 0;
    workletSampleRate = 0;
    cleanupState.errors.length = 0;
    try {
      audioContext = audioContextFactory();
      if (!audioContext || typeof audioContext.resume !== "function" || !audioContext.audioWorklet || typeof audioContext.createMediaStreamDestination !== "function") {
        throw new CaptureError("audio-worklet-unsupported");
      }
      lastContextState = audioContext.state;
      destination = audioContext.createMediaStreamDestination();
      sinkStream = destination.stream;
      let inputPromise = null;
      if (sourceMode === "input") {
        try {
          inputPromise = Promise.resolve(requestStream({stream: sinkStream, audioContext, windowRef}));
        } catch (error) {
          inputPromise = Promise.reject(error);
        }
      }
      let resume;
      try {
        resume = audioContext.resume();
      } catch {
        throw new CaptureError("audio-context-resume-failed");
      }
      if (sourceMode === "input") {
        let requested;
        try {
          requested = await waitForStep(inputPromise, "permission-timeout", mediaErrorCode, limits?.permissionTimeoutMs ?? CAPTURE_LIMITS.permissionTimeoutMs);
        } catch (error) {
          inputPromise.then(stopLateStream, () => {});
          throw error;
        }
        if (cancelled || state !== "preparing") {
          stopLateStream(requested);
          assertPreparing();
        }
        prefetchedStream = requested;
        if (requested !== sinkStream) providerStream = requested;
        watchTracks(requested);
      }
      await waitForStep(resume, "audio-context-resume-timeout", "audio-context-resume-failed");
      assertPreparing();
      let modulePromise;
      try {
        modulePromise = audioContext.audioWorklet.addModule(workletUrl);
      } catch {
        throw new CaptureError("audio-worklet-load-failed");
      }
      await waitForStep(modulePromise, "audio-worklet-load-timeout", "audio-worklet-load-failed");
      assertPreparing();
      if (!sessionLive(snapshot())) throw new CaptureError("session-not-authorized");
      lifecycle = createCaptureLifecycle({
        mediaDevices: {
          getUserMedia: async () => {
            if (!sessionLive(snapshot())) throw new CaptureError("session-not-authorized");
            if (sourceMode === "input") {
              if (!prefetchedStream) throw new CaptureError("permission-error");
              return prefetchedStream;
            }
            const requested = await requestStream({stream: sinkStream, audioContext, windowRef});
            if (cancelled || state !== "preparing") {
              stopLateStream(requested);
              return requested;
            }
            if (requested !== sinkStream) providerStream = requested;
            return watchTracks(requested);
          }
        },
        audioContextFactory: async () => audioContext,
        sourceFactory: ({stream: mediaStream, audioContext: context}) => {
          try {
            return createSource(context, mediaStream);
          } catch (error) {
            recordError("create-source", error);
            throw error;
          }
        },
        limits
      });
      ready = await lifecycle.begin({
        userGesture: true,
        secureContext: true,
        authorization: {direct: true, pairingLive: true, channelOpen: true}
      });
      assertPreparing();
      if (!sessionLive(snapshot())) throw new CaptureError("session-not-authorized");
      state = "ready";
      startExpiryTimer();
      return ready;
    } catch (error) {
      const thrownCode = error instanceof CaptureError ? error.code : "capture-failed";
      const code = isTerminal() && lastError ? lastError : thrownCode;
      lastError = code;
      if (!isTerminal()) state = "failed";
      const current = lifecycle;
      lifecycle = null;
      if (current) attempt("lifecycle-cancel", () => current.cancel());
      cleanupGraph();
      throw new CaptureError(code);
    }
  }

  async function startRecording() {
    if (state !== "ready" || !lifecycle) throw new CaptureError("invalid-state");
    if (tracksEnded()) {
      cancelInternal("track-ended");
      throw new CaptureError("track-ended");
    }
    if (!sessionLive(snapshot())) {
      cancelInternal("route-lost");
      throw new CaptureError("route-lost");
    }
    state = "recording";
    try {
      const ready = await waitForStep(
        lifecycle.startRecording(),
        "first-block-timeout",
        "capture-failed"
      );
      if (!sessionLive(snapshot())) {
        cancelInternal("route-lost");
        throw new CaptureError("route-lost");
      }
      return ready;
    } catch (error) {
      const code = error instanceof CaptureError ? error.code : "capture-failed";
      lastError = code;
      if (!isTerminal()) state = "failed";
      const current = lifecycle;
      lifecycle = null;
      if (current) attempt("lifecycle-cancel", () => current.cancel());
      cleanupGraph();
      throw new CaptureError(code);
    }
  }

  function finish() {
    if (state !== "recording" || !lifecycle) throw new CaptureError("invalid-state");
    if (!sessionLive(snapshot())) {
      cancelInternal("route-lost");
      throw new CaptureError("route-lost");
    }
    let result;
    try {
      result = lifecycle.finish();
    } catch (error) {
      const code = error instanceof CaptureError ? error.code : "capture-failed";
      lastError = code;
      if (!isTerminal()) state = "failed";
      lifecycle = null;
      cleanupGraph();
      throw error instanceof CaptureError ? error : new CaptureError(code);
    }
    lifecycle = null;
    state = "completed";
    cleanupState.buffersCleared = true;
    cleanupGraph();
    return result;
  }

  function cancel() {
    cancelInternal("cancelled");
  }

  function close() {
    cancelInternal("closed");
  }

  function whenCleaned() {
    return cleanupPromise;
  }

  return {
    begin,
    startRecording,
    finish,
    cancel,
    close,
    capabilities,
    canRecord,
    readOutputPeak,
    whenCleaned,
    get state() {
      return state;
    },
    get ready() {
      return ready;
    },
    get lastError() {
      return lastError;
    },
    get sampleRate() {
      return lifecycle?.sampleRate || ready?.sampleRate || 0;
    },
    get frameCount() {
      return lifecycle?.frameCount || 0;
    },
    get bufferedBytes() {
      return lifecycle?.bufferedBytes || 0;
    },
    get workletSampleRate() {
      return workletSampleRate;
    },
    get outputPeak() {
      return outputPeak;
    },
    get contextState() {
      return lastContextState;
    },
    get mediaStream() {
      return providerStream || sinkStream;
    },
    get sourceMode() {
      return sourceMode;
    },
    get cleanup() {
      return {...cleanupState, errors: [...cleanupState.errors]};
    },
    get limits() {
      return CAPTURE_LIMITS;
    }
  };
}
