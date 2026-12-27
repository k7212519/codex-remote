// Keep real-time capture off the UI thread. The recognizer runs in its own worker.
class Capture extends AudioWorkletProcessor {
  constructor() {
    super();
    this.buffer = new Float32Array(2048);
    this.size = 0;
    this.port.onmessage = () => {
      this.stopped = true;
      this.flush();
      this.port.postMessage(null);
    };
  }
  flush() {
    if (!this.size) return;
    const chunk = this.buffer.slice(0, this.size);
    this.port.postMessage(chunk, [chunk.buffer]);
    this.size = 0;
  }
  process(inputs) {
    if (this.stopped) return false;
    for (const sample of inputs[0][0] || []) {
      this.buffer[this.size++] = sample;
      if (this.size === this.buffer.length) this.flush();
    }
    return true;
  }
}
registerProcessor('capture', Capture);
