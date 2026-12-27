import { loadScript } from './core.js';
let model, active;
export const speaking = () => !!active;
export function endVoice(cancel = false) {
  if (!active) return;
  if (cancel || !active.stop) active.finish();
  else active.stop();
}

async function localModel(voice) {
  if (model?.ready) return model;
  voice.status('正在准备离线中文模型… 再点一次取消');
  const result = await fetch('/voice', {
    method: 'POST',
    headers: { 'X-Codex-Web': '1' },
    signal: voice.abort.signal,
  });
  if (!result.ok) throw Error((await result.json()).error);
  if (!window.Vosk) await loadScript('/vosk.js');
  if (active !== voice) return;
  const candidate = new Vosk.Model(location.origin + '/voice-cn-022.tar.gz', -1);
  await new Promise((resolve, reject) => {
    const timeout = setTimeout(fail, 90000);
    function fail() {
      clearTimeout(timeout);
      candidate.terminate();
      reject(Error('无法加载中文模型，可切换到浏览器听写'));
    }
    candidate.on('error', fail);
    candidate.on('load', ({ result }) => {
      clearTimeout(timeout);
      result ? resolve() : fail();
    });
    voice.abort.signal.addEventListener('abort', fail, { once: true });
    voice.detach = () => voice.abort.signal.removeEventListener('abort', fail);
  });
  voice.detach();
  model = candidate;
  return model;
}
async function offline(voice) {
  const m = await localModel(voice);
  if (active !== voice) return;
  voice.status('请允许使用麦克风');
  const stream = await navigator.mediaDevices.getUserMedia({
    audio: { channelCount: 1, noiseSuppression: true },
    video: false,
  });
  const release = () => stream.getTracks().forEach((track) => track.stop());
  if (active !== voice) {
    release();
    return;
  }
  voice.cleanup = release;
  const ctx = new AudioContext({ sampleRate: 16000 });
  let recognizer, processor, source;
  function disconnect() {
    release();
    source?.disconnect();
    processor?.disconnect();
    if (ctx.state !== 'closed') ctx.close();
  }
  voice.cleanup = () => {
    disconnect();
    recognizer?.remove();
  };
  await ctx.resume();
  await ctx.audioWorklet.addModule(new URL('./capture.js', import.meta.url));
  if (active !== voice) return;
  recognizer = new m.KaldiRecognizer(ctx.sampleRate);
  let stopping = false;
  recognizer.on('partialresult', ({ result }) => voice.status(result.partial || '正在听写…'));
  recognizer.on('result', ({ result }) => {
    voice.insert(result.text.replace(/(?<=\p{Script=Han})\s+(?=\p{Script=Han})/gu, ''));
    if (finalizing) voice.finish();
  });
  recognizer.on('error', () => voice.finish('听写失败，请重新尝试'));
  source = ctx.createMediaStreamSource(stream);
  processor = new AudioWorkletNode(ctx, 'capture', { numberOfOutputs: 0 });
  let finalizing = false;
  processor.port.onmessage = ({ data }) => {
    if (active !== voice) return;
    if (data) recognizer.acceptWaveformFloat(data, ctx.sampleRate);
    else {
      disconnect();
      finalizing = true;
      recognizer.retrieveFinalResult();
    }
  };
  source.connect(processor);
  voice.stop = () => {
    if (stopping) return;
    stopping = true;
    release();
    voice.status('正在整理听写…');
    processor.port.postMessage('stop');
    setTimeout(() => voice.finish(), 5000);
  };
  voice.status('正在离线听写… 再点一次结束');
}
// The Mac accepts one bounded 24 kHz mono PCM utterance. Never send a
// thread ID, a partial recording on cancellation, or a transcription as a command.
async function remote(voice, upload, engine) {
  voice.status('请允许使用麦克风');
  const stream = await navigator.mediaDevices.getUserMedia({
    audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true },
    video: false,
  });
  const release = () => stream.getTracks().forEach((t) => t.stop());
  if (active !== voice) {
    release();
    return;
  }
  voice.cleanup = release;
  const ctx = new AudioContext({ sampleRate: 24000 });
  let source,
    processor,
    timer,
    samples = 0,
    stopping = false;
  const blocks = [];
  function close() {
    clearTimeout(timer);
    release();
    source?.disconnect();
    processor?.disconnect();
    if (ctx.state !== 'closed') void ctx.close();
  }
  voice.cleanup = () => {
    close();
    blocks.length = 0;
  };
  await ctx.resume();
  await ctx.audioWorklet.addModule(new URL('./capture.js', import.meta.url));
  if (active !== voice) return;
  source = ctx.createMediaStreamSource(stream);
  processor = new AudioWorkletNode(ctx, 'capture', { numberOfOutputs: 0 });
  voice.stop = () => {
    if (stopping) return;
    stopping = true;
    clearTimeout(timer);
    release();
    processor.port.postMessage('stop');
    voice.status('正在整理录音…');
    timer = setTimeout(() => voice.finish('麦克风未响应，请重试'), 4000);
  };
  processor.port.onmessage = async ({ data }) => {
    if (active !== voice) return;
    if (data) {
      const pcm = new Int16Array(Math.min(data.length, 1440000 - samples));
      for (let i = 0; i < pcm.length; i++) pcm[i] = Math.round(Math.max(-1, Math.min(1, data[i])) * 32767);
      blocks.push(pcm);
      samples += pcm.length;
      if (!stopping) voice.status('正在录音 · ' + Math.floor(samples / 24000) + ' / 60 秒　再点一次转写');
      if (samples === 1440000) voice.stop();
      return;
    }
    close();
    if (samples < 2400) return voice.finish('录音太短，请重试');
    voice.stop = null;
    voice.status(
      engine === 'mac' ? 'Mac 正在离线转写… 再点一次取消' : 'Mac 上的 Codex 正在转写… 再点一次取消'
    );
    try {
      const result = await upload(new Blob(blocks, { type: 'application/octet-stream' }), voice.abort.signal);
      if (!result.text?.trim()) throw Error('未识别到语音');
      voice.insert(result.text);
      voice.finish();
    } catch (e) {
      voice.finish(e.message);
    }
  };
  source.connect(processor);
  timer = setTimeout(() => voice.stop?.(), 60000);
}
function browser(voice) {
  const Engine = window.SpeechRecognition || window.webkitSpeechRecognition;
  if (!Engine) throw Error('当前浏览器未提供语音识别，请在设置选择离线中文');
  const engine = new Engine();
  engine.lang = localStorage.language || 'zh-CN';
  engine.interimResults = true;
  engine.continuous = true;
  engine.onresult = (e) => {
    let partial = '';
    for (let i = e.resultIndex; i < e.results.length; i++) {
      const result = e.results[i];
      if (result.isFinal) voice.insert(result[0].transcript);
      else partial += result[0].transcript;
    }
    voice.status(partial || '正在听写…');
  };
  engine.onerror = (e) =>
    voice.finish(
      {
        'not-allowed': '未获麦克风权限',
        network: '语音识别网络异常，请改用离线听写',
        'no-speech': '未听到语音',
      }[e.error] || '浏览器听写不可用，请选择离线中文'
    );
  engine.onend = () => voice.finish();
  voice.cleanup = () => engine.abort();
  voice.stop = () => {
    engine.stop();
    setTimeout(() => voice.finish(), 5000);
  };
  engine.start();
  voice.status('正在使用浏览器听写… 再点一次结束');
}
export async function prepareOffline(status) {
  if (active) return;
  const v = {
    abort: new AbortController(),
    status,
    finish() {
      v.abort.abort();
      active = null;
    },
  };
  active = v;
  try {
    await localModel(v);
  } finally {
    if (active === v) active = null;
  }
}
async function audioFile(voice, file, engine, upload) {
  if (!file.size || file.size > 24 * 1024 * 1024) throw Error('请使用 24 MB 以内的录音');
  const hz = engine === 'offline' ? 16000 : 24000;
  voice.status('正在读取录音…');
  const decoder = new OfflineAudioContext(1, 1, hz);
  const audio = await decoder.decodeAudioData(await file.arrayBuffer());
  if (audio.duration > 60 || audio.duration < 0.1) throw Error('录音时长须在 0.1 到 60 秒之间');
  const samples = audio.getChannelData(0);
  if (active !== voice) return;
  if (engine === 'offline') {
    const m = await localModel(voice);
    if (active !== voice) return;
    const rec = new m.KaldiRecognizer(hz);
    voice.cleanup = () => rec.remove();
    rec.on('error', () => voice.finish('无法转写录音'));
    rec.on('result', ({ result }) => {
      voice.insert(result.text);
      voice.finish(result.text ? '' : '未识别到语音');
    });
    rec.acceptWaveformFloat(samples, hz);
    rec.retrieveFinalResult();
    return;
  }
  voice.status('Mac 正在转写…');
  const pcm = Int16Array.from(samples, (x) => Math.round(Math.max(-1, Math.min(1, x)) * 32767));
  const result = await upload(new Blob([pcm]), voice.abort.signal);
  voice.insert(result.text);
  voice.finish(result.text ? '' : '未识别到语音');
}
export async function dictate({ status, insert, done, upload, engine, file }) {
  if (active) return endVoice();
  const voice = {
    abort: new AbortController(),
    status: (text) => {
      if (active === voice) status(text);
    },
    insert: (text) => {
      if (active === voice && text) insert(text);
    },
    finish(message) {
      if (active !== voice) return;
      active = null;
      voice.abort.abort();
      voice.cleanup?.();
      status('');
      done(message);
    },
  };
  active = voice;
  try {
    if (file) return await audioFile(voice, file, engine, upload);
    if (!navigator.mediaDevices?.getUserMedia) throw Error('当前浏览器不支持直接录音，请选择音频文件');
    if (engine === 'codex' || engine === 'mac') await remote(voice, upload, engine);
    else if (engine === 'browser') browser(voice);
    else await offline(voice);
  } catch (e) {
    voice.finish(e.name === 'NotAllowedError' ? '请在浏览器中允许麦克风权限' : e.message);
  }
}
document.addEventListener('visibilitychange', () => {
  if (document.hidden) endVoice(true);
});
addEventListener('pagehide', () => endVoice(true));
