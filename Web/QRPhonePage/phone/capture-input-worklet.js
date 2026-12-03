class Stage3C3InputProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this.active = false;
    this.port.onmessage = event => {
      const type = event?.data?.type;
      if (type === "start") this.active = true;
      if (type === "stop") this.active = false;
    };
    this.port.postMessage({type: "ready", sampleRate});
  }

  process(inputs, outputs) {
    const output = outputs[0];
    if (output) {
      for (const channel of output) channel.fill(0);
    }
    if (!this.active) return true;
    const channels = inputs[0];
    if (!channels || channels.length === 0 || !channels[0] || channels[0].length === 0) return true;
    const length = channels[0].length;
    const samples = new Float32Array(length);
    for (let index = 0; index < length; index++) {
      let sum = 0;
      for (const channel of channels) {
        const value = channel[index];
        sum += Number.isFinite(value) ? value : 0;
      }
      samples[index] = sum / channels.length;
    }
    this.port.postMessage({type: "block", samples});
    return true;
  }
}

registerProcessor("stage3c3-input", Stage3C3InputProcessor);
